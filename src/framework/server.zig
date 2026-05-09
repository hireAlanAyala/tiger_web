const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const http = @import("http.zig");
const ConnectionType = @import("connection.zig").ConnectionType;
const Time = @import("time.zig").Time;
const constants = @import("constants.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.server));
const Trace = @import("../trace.zig");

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

    const Connection = ConnectionType(IO);
    const msg_types = @import("../message.zig");
    // Resolved Handlers — native or sidecar, selected at comptime.
    // Handlers are per-slot on the server. The SM doesn't see handlers.
    const Handlers = App.HandlersForType(Storage, IO);
    const Wal = App.Wal;

    // Socket bus — control plane for sidecar READY handshake and
    // lifecycle detection. No data frames — all traffic is SHM.
    const SidecarBus = if (App.sidecar_enabled) blk: {
        const mbus = @import("../framework/message_bus.zig");
        const proto = @import("../protocol.zig");
        const slots_per_conn: u16 =
            (@as(u16, constants.pipeline_slots_max) + App.sidecar_count - 1) /
            App.sidecar_count;
        const raw_queue: u16 = slots_per_conn * (1 + proto.queries_max);
        break :blk mbus.MessageBusType(IO, .{
            .send_queue_max = if (raw_queue > 255) 255 else @intCast(raw_queue),
            .frame_max = proto.frame_max,
            .connections_max = App.sidecar_count,
        });
    } else void;

    // SHM dispatch — 1-RT and 2-RT protocol over shared memory.
    const ShmBus = if (App.sidecar_enabled)
        @import("shm_bus.zig").SharedMemoryBusType(.{
            .slot_count = @import("constants.zig").pipeline_slots_max,
        })
    else
        void;
    const ShmDispatch = if (App.sidecar_enabled)
        @import("../sidecar_dispatch.zig").SidecarDispatchType(ShmBus)
    else
        void;

    // Worker dispatch — concurrent CALL/RESULT over a separate SHM region.
    const WorkerDispatch = if (App.sidecar_enabled)
        @import("worker_dispatch.zig").WorkerDispatchType(
            @import("constants.zig").in_flight_workers_max,
        )
    else
        void;

    // Pipeline slot count. Sidecar mode pairs slots 1:1 with bus
    // connections (one in-flight request per sidecar connection).
    // Native mode uses `constants.pipeline_slots_max` directly —
    // per Decision A's substep 2.2, native is no longer locked at
    // 1; the staged commit_dispatch loop already supports N
    // concurrent slots.
    const slots_max: u8 = if (App.sidecar_enabled)
        SidecarBus.connections_max
    else
        constants.pipeline_slots_max;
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

        /// Pipeline stage for each slot. Stages progress forward:
        /// idle → route → prefetch → handle → render → idle.
        /// `handle_wait` is a stall state (waiting for handle_lock).
        /// Sidecar additions per substep 2.3 (`runtime-topology.md`):
        /// - `route_prefetch_pending`: 2-RT slot awaiting sidecar's
        ///   route+prefetch RESULT
        /// - `handle_pending`: slot awaiting sidecar's handle RESULT
        /// - `execute_writes`: server applies parsed handle writes
        ///   (sidecar-only stage between handle_pending and render)
        /// For native ops, all stages complete in one tick. For sidecar
        /// ops, `route_prefetch_pending`/`handle_pending` span ticks
        /// until `on_frame` fires `commit_dispatch_resume`.
        const CommitStage = enum {
            idle, // No request in pipeline
            route, // Resolve raw HTTP to typed Message
            prefetch, // Auth + handler data loading (native: SQL; 2-RT: send route_prefetch CALL)
            handle, // Execute handler (native: in-process; sidecar: send handle_render CALL)
            handle_wait, // Waiting for handle_lock (another slot writing)
            handle_pending, // Sidecar: awaiting handle_render RESULT
            route_prefetch_pending, // 2-RT sidecar: awaiting route+prefetch RESULT
            // 2-RT sidecar: framework runs declared prefetch SQL + sends handle_render CALL.
            execute_route_prefetch,
            execute_writes, // Sidecar: framework applies parsed handle writes (post-handle_pending)
            render, // Render HTML + encode response
        };

        const PipelineResponse = msg_types.PipelineResponse;

        /// Per-slot sidecar state — comptime-empty in pure-native deployments.
        /// Validity is encoded in `slot.stage` (per Decision Q1 revised:
        /// stage-encoded validity, not tagged-union variant). Sidecar
        /// stages (`handle_pending`, `route_prefetch_pending`,
        /// `execute_writes`, also `handle` and `render` for sidecar ops)
        /// imply the sidecar fields are populated; pair assertions at use
        /// sites verify.
        ///
        /// Buffers (`route_buf`, `handle_buf`) live at stable addresses
        /// inside the slot, which lives in the fixed `pipeline_slots`
        /// array. Slices are NOT stored — offset+length integer pairs
        /// + accessor methods compute slices on demand against the
        /// stable buffer (avoids slice invalidation that would break a
        /// tagged-union storage model).
        // TODO(2.4): swap `App.sidecar_enabled` for `App.has_sidecar_handlers`
        // once substep 2.4 introduces the manifest-derived predicate. The
        // current build flag is the proxy during the migration window.
        const SidecarSlot = if (App.sidecar_enabled) struct {
            const sidecar_consts = struct {
                const msg_mod = @import("../message.zig");
                const proto = @import("../protocol.zig");
                pub const route_result_max = 1 + 16 + msg_mod.body_max;
                pub const status_max = 64;
                pub const write_params_max = 16 * (1 + 8);
                pub const status_section = 2 + status_max;
                pub const write_entry_max = 2 + proto.sql_max + 1 + write_params_max;
                pub const write_section = 1 + proto.writes_max * write_entry_max;
                pub const dispatch_entry_max: usize = 1 +
                    @as(usize, constants.worker_name_max) + 2 +
                    @as(usize, constants.worker_args_max);
                pub const dispatch_section = 1 +
                    @as(usize, constants.dispatches_per_handle_max) * dispatch_entry_max;
                pub const handle_result_max = status_section + 1 + write_section + dispatch_section;
            };

            request_id: u64 = 0,
            sequence: u32 = 0,
            operation: msg_types.Operation = .root,
            is_mutation: bool = false,

            /// Worker completion: WAL op of the dispatch this slot
            /// completes. 0 = normal HTTP request. Non-zero = worker
            /// completion: `commit_execute_writes` records a WAL
            /// completion entry and resolves the pending index.
            worker_completes_op: u64 = 0,

            /// Per-slot CALL+RESULT buffers — stable address, sized to
            /// stage maximums.
            route_buf: [sidecar_consts.route_result_max]u8 = undefined,
            route_len: u16 = 0,
            handle_buf: [sidecar_consts.handle_result_max]u8 = undefined,
            handle_len: u16 = 0,

            /// Parsed handle-result scalars.
            handle_status: msg_types.Status = .ok,
            handle_session_action: msg_types.SessionAction = .none,
            handle_write_count: u8 = 0,
            handle_dispatch_count: u8 = 0,
            body_len: u16 = 0,

            /// Slice-via-offset fields. Compute slice on demand against
            /// the stable buffer — never store slice values in the
            /// struct (would invalidate on any struct copy).
            handle_writes_offset: u16 = 0,
            handle_writes_len: u16 = 0,
            handle_dispatches_offset: u16 = 0,
            handle_dispatches_len: u16 = 0,
            html_offset: u16 = 0,
            html_len: u16 = 0,

            pub fn handle_writes(self: *const SidecarSlot) []const u8 {
                return self.handle_buf[self.handle_writes_offset..][0..self.handle_writes_len];
            }
            pub fn handle_dispatches(self: *const SidecarSlot) []const u8 {
                const off = self.handle_dispatches_offset;
                return self.handle_buf[off..][0..self.handle_dispatches_len];
            }
            pub fn html(self: *const SidecarSlot) []const u8 {
                return self.handle_buf[self.html_offset..][0..self.html_len];
            }
        } else struct {};

        /// Pipeline slot — owns all per-request state for one in-flight pipeline.
        /// One slot per sidecar connection (pipeline_slots_max = sidecar_count).
        /// Native handlers use 1 slot (synchronous, all stages complete in one tick).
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
            identity: ?msg_types.PrefetchIdentity = null,
            /// Tick when the pipeline started waiting for sidecar response.
            /// Used for response timeout — SIGKILL if exceeded.
            pending_since: u32 = 0,
            /// Sidecar per-slot state — comptime-empty in pure-native.
            /// Populated when stage is in the sidecar set (route_prefetch_pending,
            /// handle_pending, execute_writes, plus sidecar-side handle/render).
            sidecar: SidecarSlot = .{},

            /// Reset pipeline state to idle. Uses struct default init —
            /// total by construction, can't miss a field when new ones are added.
            fn reset(slot: *PipelineSlot) void {
                slot.* = .{};
            }
        };

        /// Log metrics every 10,000 ticks (~100s at 10ms/tick).
        const metrics_interval_ticks = 10_000;

        /// Sidecar response deadline: 5 seconds at 10ms/tick.
        /// If the pipeline has been pending (waiting for sidecar
        /// RESULT) for this many ticks, terminate the connection.
        /// A stuck handler (infinite loop, deadlocked await, long GC)
        /// blocks the serial pipeline — all requests stall.
        const sidecar_response_timeout_ticks: u32 = 500;

        // --- Fields ---

        io: *IO,
        state_machine: *StateMachine,
        tracer: *Trace.Tracer,
        time: Time,

        listen_fd: IO.fd_t,

        connections: []Connection,
        connections_used: u32,

        /// TB pattern: suspended connections queue. Connections with
        /// a complete request that couldn't be dispatched (no free
        /// pipeline slot). Drained when a slot frees up.
        suspended_head: ?*Connection = null,
        suspended_tail: ?*Connection = null,

        wal: ?*Wal,
        /// Assembly scratch — used by wal.append_writes to build the entry
        /// (header + writes) before writing to disk.
        wal_scratch: [@import("wal.zig").entry_max]u8 = undefined,
        /// Recording scratch — WriteView records SQL writes here during commit.
        /// Separate from wal_scratch to avoid aliasing in append_writes.
        wal_record_scratch: [@import("wal.zig").entry_max]u8 = undefined,

        /// Worker pending dispatch index — tracks unresolved worker dispatches.
        /// Rebuilt from WAL on startup, updated on dispatch/completion/dead.
        pending_index: Wal.PendingIndex = .{},

        tick_count: u32,
        pipeline_slots: [pipeline_slots_max]PipelineSlot = .{@as(
            PipelineSlot,
            .{},
        )} ** pipeline_slots_max,
        /// Which slot holds the exclusive write lock (null = free).
        /// SQLite WAL mode allows concurrent reads but one writer.
        /// Only one slot can be in .handle at a time; others wait
        /// in .handle_wait until the lock is released.
        handle_lock: ?u8 = null,
        /// Round-robin index for find_free_slot dispatch.
        next_slot: u8 = 0,
        /// Re-entrancy guard for commit_dispatch (TB pattern at
        /// `vsr/replica.zig:448, 4371-4544`). Server-level (one per
        /// process) rather than per-slot — prevents cross-slot
        /// recursion when a callback fires
        /// `commit_dispatch_resume(slot_b)` mid-`commit_dispatch(slot_a)`.
        /// Per Decision A in `docs/plans/runtime-topology.md`.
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
        // Server-owned identifiers + mutation-ordering watermark for
        // the unified pipeline. Currently coexist with sidecar_dispatch's
        // copies during the migration window; the deletion checklist
        // removes the dispatcher's copies once on_frame is fully rewired.

        /// Monotonic SHM CALL request_id counter. Was on
        /// `sidecar_dispatch.next_request_id` — moves to server so
        /// `on_frame` can look up by request_id directly against
        /// `pipeline_slots`. Substep 2.3c widens to u64.
        sidecar_next_request_id: u32 = 1,

        /// Monotonic sequence counter for mutation-order tracking.
        /// Was on `sidecar_dispatch.next_sequence`.
        sidecar_next_sequence: u32 = 1,

        /// Write-boundary watermark — highest sequence number whose
        /// writes have committed. Prefetch for sequence S can proceed
        /// once `last_committed_mutation_seq >= prior mutations` (i.e.,
        /// `pending_mutation_count == 0` or `lowest_pending_mutation_seq > S`).
        /// Was on `sidecar_dispatch`; moves to server because mutation
        /// ordering is server-wide, not per-dispatcher.
        sidecar_last_committed_mutation_seq: u32 = 0,
        sidecar_pending_mutation_count: u32 = 0,
        sidecar_lowest_pending_mutation_seq: u32 = std.math.maxInt(u32),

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
        // Replica embeds MessageBus). Comptime-eliminated when
        // sidecar_enabled = false (void fields, zero bytes).
        shm_dispatch: if (App.sidecar_enabled) ShmDispatch else void =
            if (App.sidecar_enabled) .{} else {},
        shm_bus: if (App.sidecar_enabled) ShmBus else void = if (App.sidecar_enabled) .{} else {},
        worker_dispatch: if (App.sidecar_enabled) WorkerDispatch else void =
            if (App.sidecar_enabled) .{} else {},
        sidecar_bus: SidecarBus = if (App.sidecar_enabled) undefined else {},

        /// Per-connection READY state. Each connection validates its
        /// own READY handshake independently. find_free_slot checks
        /// this to skip slots whose connections aren't ready.
        /// Comptime-eliminated when sidecar is disabled.
        sidecar_connections_ready: if (App.sidecar_enabled)
            [App.sidecar_count]bool
        else
            void = if (App.sidecar_enabled)
            .{false} ** App.sidecar_count
        else {},

        /// Whether any sidecar connection is ready.
        ///
        /// Two independent channels must both be up:
        /// - Data channel (SHM): shm_bus.ready — set once at init,
        ///   indicates the SHM region exists and is mapped.
        /// - Control channel (Unix socket): sidecar_connections_ready —
        ///   set after the READY handshake, cleared on disconnect.
        ///
        /// The control channel gates dispatch because it's the only way
        /// to detect sidecar liveness. A process that opens SHM but
        /// never sends READY is treated as not connected (returns 503).
        /// The supervisor enforces the startup sequence: sidecar connects
        /// via Unix socket, sends READY, then starts polling SHM.
        ///
        /// Read by main.zig for supervisor wiring and by
        /// process_inbox for 503 gating.
        pub fn sidecar_any_ready(server: *const Server) bool {
            comptime assert(App.sidecar_count > 0 or !App.sidecar_enabled);
            if (!App.sidecar_enabled) return false;
            if (!server.shm_bus.ready) return false;
            for (server.sidecar_connections_ready) |ready| {
                if (ready) return true;
            }
            return false;
        }

        /// True iff some sidecar is in the handshake window: the Unix
        /// socket has been accepted (`Connection.state == .connected`)
        /// but the READY frame hasn't been processed yet
        /// (`!sidecar_connections_ready[i]`).
        ///
        /// Distinguishes transient startup races from permanent
        /// unavailability. A request arriving during this window
        /// should **suspend**, not 503 — the next tick's
        /// `tick_connections` drains any pending READY, then
        /// `resume_suspended` re-dispatches. Reproducibly exercised
        /// by `sim_sidecar.zig`'s "HTTP before READY → suspend then
        /// succeed" and "startup race" tests.
        pub fn sidecar_any_connection_in_handshake(server: *const Server) bool {
            comptime assert(App.sidecar_count > 0 or !App.sidecar_enabled);
            if (!App.sidecar_enabled) return false;
            for (0..App.sidecar_count) |i| {
                if (server.sidecar_connections_ready[i]) continue;
                if (server.sidecar_bus.connections[i].state == .connected) return true;
            }
            return false;
        }

        /// Compute the IO wait budget for the next tick.
        ///
        /// Sidecar responses arrive over shared memory with no kernel
        /// notification, so when any SHM slot is in-flight we must poll
        /// continuously. Returning 0 turns the next `run_for_ns` into a
        /// non-blocking drain — this is the same mechanism that achieved
        /// 57K req/s before it was accidentally removed (see commit
        /// 98c0b88). When no slot is pending, or when the sidecar is
        /// disabled at compile time, fall through to `base_ns` to save CPU.
        ///
        /// Keeping this decision inside the server prevents `main.zig` from
        /// needing to reason about SHM pipeline state.
        pub fn tick_wait_ns(server: *const Server, base_ns: u64) u64 {
            // A zero base_ns combined with no pending SHM would produce a
            // zero wait and spin the tick loop — the caller's bug.
            assert(base_ns > 0);

            if (!App.sidecar_enabled) return base_ns;
            for (&server.shm_dispatch.entries) |*entry| {
                if (entry.stage != .free) return 0;
            }
            return base_ns;
        }

        /// Initialize the server. Allocates the connection pool on the heap.
        /// When sidecar_enabled, also initializes the embedded Bus and Client,
        /// wires per-slot handlers, and starts listening on the socket path.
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

            return Server{
                .io = io,
                .state_machine = state_machine,
                .tracer = tracer,
                .time = time,
                .listen_fd = listen_fd,
                .connections = connections,
                .connections_used = 0,
                .wal = wal,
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

            // Sidecar-readiness gating. Three cases:
            //   a) Any sidecar is READY → fall through to dispatch.
            //   b) No sidecar is READY but a Unix socket is accepted
            //      and awaiting READY → suspend. Next tick's
            //      tick_connections processes the pending READY and
            //      resume_suspended re-dispatches. Closes the startup
            //      race exercised by sim_sidecar's "HTTP before READY"
            //      tests.
            //   c) No sidecar is READY and none is mid-handshake → 503
            //      immediately. Sidecar is genuinely unavailable;
            //      caller should retry after supervisor restart.
            if (App.sidecar_enabled and !server.sidecar_any_ready()) {
                if (server.sidecar_any_connection_in_handshake()) {
                    server.suspend_connection(conn);
                    return;
                }
                const resp = sidecar_unavailable_response(conn);
                conn.keep_alive = false;
                conn.set_response(resp.offset, resp.len);
                return;
            }

            // Already dispatched to a slot — don't double-dispatch.
            if (server.connection_dispatched(conn)) return;

            // SHM dispatch — 1-RT/2-RT pipelined protocol.
            if (App.sidecar_enabled) {
                server.try_shm_dispatch(conn);
                return;
            }

            // Native path — sequential slot-based dispatch.
            const slot = server.find_free_slot() orelse {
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
        // SHM dispatch — 1-RT/2-RT pipelined protocol
        // =============================================================

        const prefetch_specs = @import("../generated/prefetch.generated.zig");

        fn try_shm_dispatch(server: *Server, conn: *Connection) void {
            if (!App.sidecar_enabled) unreachable;
            assert(conn.state == .ready);

            const entry = server.shm_dispatch.acquire_entry() orelse {
                // All slots occupied. Check if sidecar is stuck — if all
                // slots have been pending longer than the response timeout,
                // the sidecar is overloaded or dead. Fast-fail with 503
                // instead of queueing (prevents latency pileup).
                if (server.all_slots_stuck()) {
                    const resp = sidecar_unavailable_response(conn);
                    conn.keep_alive = false;
                    conn.set_response(resp.offset, resp.len);
                    return;
                }
                if (_batch_profile_enabled) _batch_profile_suspended +%= 1;
                server.suspend_connection(conn);
                return;
            };

            // Parse HTTP to extract method/path/body for dispatch.
            assert(conn.recv_pos > 0);
            const parsed = switch (http.parse_request(conn.recv_buf[0..conn.recv_pos])) {
                .complete => |p| p,
                .incomplete, .invalid => unreachable,
            };
            conn.is_datastar_request = parsed.is_datastar_request;
            const method = parsed.method;
            const path = parsed.path;
            const body = parsed.body;

            // 1-RT path: native route + prefetch SQL + combined CALL.
            if (server.try_dispatch_1rt(entry, conn, method, path, body)) return;

            // 2-RT fallback: send route_prefetch CALL to sidecar.
            const started = server.shm_dispatch.start_request_2rt(
                entry,
                method,
                path,
                body,
                @ptrCast(@alignCast(conn)),
                server.tick_count,
            );
            if (!started) {
                entry.reset();
                server.suspend_connection(conn);
                return;
            }
        }

        /// Returns true if ALL dispatch slots have been pending longer than
        /// half the timeout. Indicates sidecar is stuck/overloaded — new
        /// requests should fast-fail with 503 instead of queueing.
        fn all_slots_stuck(server: *Server) bool {
            if (!App.sidecar_enabled) return false;
            comptime assert(sidecar_response_timeout_ticks > 1);
            const half_timeout = sidecar_response_timeout_ticks / 2;
            assert(half_timeout > 0);
            for (&server.shm_dispatch.entries) |*entry| {
                if (entry.stage == .free) return false; // at least one free slot
                const elapsed = server.tick_count -% entry.pending_since;
                if (elapsed < half_timeout) return false; // at least one recent
            }
            return true; // all slots occupied AND all pending > half timeout
        }

        /// 1-RT dispatch: route natively, execute prefetch SQL, send
        /// combined handle_render CALL. Returns true if dispatched.
        fn try_dispatch_1rt(
            server: *Server,
            entry: *ShmDispatch.Entry,
            conn: *Connection,
            method: http.Method,
            path: []const u8,
            body: []const u8,
        ) bool {
            assert(path.len > 0);
            assert(entry.stage == .free);
            defer if (constants.verify) server.invariants();

            const message = @import("../message.zig");
            const route_result = native_route(method, path) orelse return false;

            // Build Message with operation + id + body.
            var msg = std.mem.zeroes(message.Message);
            msg.operation = route_result.operation;
            msg.id = route_result.id;
            if (body.len > 0 and body.len <= message.body_max) {
                stdx.copy_disjoint(.exact, u8, msg.body[0..body.len], body);
            }

            // Look up prefetch spec. null = 2-RT fallback.
            const op_idx = @intFromEnum(msg.operation);
            if (op_idx >= prefetch_specs.specs.len) return false;
            const spec = &(prefetch_specs.specs[op_idx] orelse return false);

            // Execute prefetch SQL → serialized row sets.
            var rows_buf: [@import("../protocol.zig").frame_max]u8 = undefined;
            const prefetch_result = execute_prefetch_queries(
                server.state_machine.storage,
                spec,
                &msg,
                body,
                &rows_buf,
            );

            // Send combined CALL.
            return server.shm_dispatch.start_combined_request(
                entry,
                msg.operation,
                msg,
                body,
                rows_buf[0..prefetch_result.rows_len],
                prefetch_result.row_set_count,
                @ptrCast(@alignCast(conn)),
                server.tick_count,
            );
        }

        /// Match HTTP method + path → operation using the compiled route
        /// table. Pure pattern matching — no handler logic.
        fn native_route(
            method: http.Method,
            path: []const u8,
        ) ?struct { operation: @import("../message.zig").Operation, id: u128 } {
            assert(path.len > 0);
            assert(path[0] == '/');
            const parse = @import("parse.zig");
            const gen = @import("../generated/routes.generated.zig");

            // Focus CLI mode: skip native routing. All dispatch goes through
            // 2-RT to the sidecar which owns route matching for user handlers.
            // This flag is only set for the focus binary (not sim tests which
            // exercise 1-RT with native routes + sidecar_enabled).
            if (@import("build_options").skip_native_routes) return null;

            const query_sep = std.mem.indexOfScalar(u8, path, '?');
            const clean_path = if (query_sep) |q| path[0..q] else path;

            inline for (gen.routes) |route| {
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
                        return .{ .operation = route.operation, .id = matched_id };
                    }
                }
            }
            return null;
        }

        /// Execute prefetch SQL queries and serialize row sets into rows_buf.
        fn execute_prefetch_queries(
            storage: *Storage,
            spec: *const prefetch_specs.PrefetchSpec,
            msg: *const @import("../message.zig").Message,
            body: []const u8,
            rows_buf: *[@import("../protocol.zig").frame_max]u8,
        ) struct { rows_len: usize, row_set_count: u8 } {
            assert(spec.queries.len <= std.math.maxInt(u8));
            var rows_pos: usize = 0;
            const row_set_count: u8 = @intCast(spec.queries.len);

            for (spec.queries) |query| {
                var param_buf: [4096]u8 = undefined;
                const params = assemble_query_params(query.params, msg, body, &param_buf);

                const result = storage.query_raw(
                    query.sql,
                    param_buf[0..params.len],
                    params.count,
                    query.mode,
                    rows_buf[rows_pos..],
                );

                if (result) |rows| {
                    rows_pos += rows.len;
                } else if (rows_pos + 6 <= rows_buf.len) {
                    // Empty row set header: col_count=0, row_count=0.
                    std.mem.writeInt(u16, rows_buf[rows_pos..][0..2], 0, .big);
                    std.mem.writeInt(u32, rows_buf[rows_pos + 2 ..][0..4], 0, .big);
                    rows_pos += 6;
                }
            }

            assert(rows_pos <= rows_buf.len);
            return .{ .rows_len = rows_pos, .row_set_count = row_set_count };
        }

        /// Assemble binary wire-format params for a prefetch query.
        /// Returns the param count and total byte length in param_buf.
        fn assemble_query_params(
            params: []const prefetch_specs.ParamSpec,
            msg: *const @import("../message.zig").Message,
            body: []const u8,
            param_buf: *[4096]u8,
        ) struct { len: usize, count: u8 } {
            assert(msg.operation != .root);
            const proto = @import("../protocol.zig");
            var pos: usize = 0;
            var count: u8 = 0;

            for (params) |p| {
                switch (p.source) {
                    .id => {
                        // CLAUDE.md: no std.fmt in hot paths.
                        // stdx.write_uuid_to_buf has a comptime roundtrip
                        // self-test against parse_uuid; ~100x faster than
                        // std.fmt.bufPrint("{x:0>32}", ...) on ReleaseFast.
                        const id_buf = param_buf[pos + 3 ..][0..32];
                        stdx.write_uuid_to_buf(id_buf, msg.id);
                        const id_hex: []u8 = id_buf;
                        param_buf[pos] = @intFromEnum(proto.TypeTag.text);
                        std.mem.writeInt(
                            u16,
                            param_buf[pos + 1 ..][0..2],
                            @intCast(id_hex.len),
                            .big,
                        );
                        pos += 3 + id_hex.len;
                        count += 1;
                    },
                    .body_field => {
                        const val = json_extract_string(body, p.field) orelse break;
                        param_buf[pos] = @intFromEnum(proto.TypeTag.text);
                        std.mem.writeInt(u16, param_buf[pos + 1 ..][0..2], @intCast(val.len), .big);
                        pos += 3;
                        stdx.copy_disjoint(.exact, u8, param_buf[pos..][0..val.len], val);
                        pos += val.len;
                        count += 1;
                    },
                    .literal_int => {
                        param_buf[pos] = @intFromEnum(proto.TypeTag.integer);
                        std.mem.writeInt(i64, param_buf[pos + 1 ..][0..8], p.int_val, .little);
                        pos += 9;
                        count += 1;
                    },
                    .body_json_array => {
                        param_buf[pos] = @intFromEnum(proto.TypeTag.text);
                        pos += 3;
                        const json_val = build_json_array_param(
                            body,
                            p.field,
                            p.subfield,
                            param_buf[pos..],
                        ) orelse break;
                        std.mem.writeInt(
                            u16,
                            param_buf[pos - 2 ..][0..2],
                            @intCast(json_val.len),
                            .big,
                        );
                        pos += json_val.len;
                        count += 1;
                    },
                    .none => {},
                }
            }

            return .{ .len = pos, .count = count };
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

        /// 2-RT: execute SQL declarations from route_prefetch result,
        /// serialize row sets, send handle_render CALL.
        fn process_route_prefetch_complete(server: *Server, entry: *ShmDispatch.Entry) void {
            const proto = @import("../protocol.zig");
            const data = entry.route_buf[0..entry.route_len];
            if (data.len == 0) {
                // No SQL declarations — send handle_render with no rows.
                server.send_handle_render_for_entry(entry, &.{}, 0);
                return;
            }

            // Parse: [query_count:1][queries...][key_count:1][keys...]
            var pos: usize = 0;
            const query_count = data[pos];
            pos += 1;

            var rows_buf: [proto.frame_max]u8 = undefined;
            var rows_pos: usize = 0;

            for (0..query_count) |_| {
                if (!server.execute_prefetch_query(data, &pos, &rows_buf, &rows_pos)) break;
            }

            // Key declarations follow the queries; we skip them here — they
            // are consumed by the TS sidecar's requests map, not by native
            // prefetch execution.
            server.send_handle_render_for_entry(entry, rows_buf[0..rows_pos], query_count);
        }

        /// Parse one query declaration from the stream, execute it against
        /// storage, and append the row set to `rows_buf`. Advances `pos`
        /// past the consumed bytes and `rows_pos` past the appended rows.
        /// Returns false if the stream is malformed — caller breaks out.
        ///
        /// Wire format of one declaration:
        ///   [mode:1][sql_len:2 BE][sql][param_count:1][params...]
        /// Params are already in wire format (matches storage.bind_raw_params).
        fn execute_prefetch_query(
            server: *Server,
            data: []const u8,
            pos: *usize,
            rows_buf: []u8,
            rows_pos: *usize,
        ) bool {
            assert(pos.* <= data.len);
            assert(rows_pos.* <= rows_buf.len);
            const proto = @import("../protocol.zig");

            if (pos.* >= data.len) return false;
            const mode_byte = data[pos.*];
            pos.* += 1;
            if (pos.* + 2 > data.len) return false;
            const sql_len = std.mem.readInt(u16, data[pos.*..][0..2], .big);
            pos.* += 2;
            if (pos.* + sql_len > data.len) return false;
            const sql = data[pos.*..][0..sql_len];
            pos.* += sql_len;
            if (pos.* >= data.len) return false;
            const param_count = data[pos.*];
            pos.* += 1;

            // Skip params to find the end of this declaration.
            const params_start = pos.*;
            for (0..param_count) |_| {
                if (pos.* >= data.len) return false;
                const tag = std.meta.intToEnum(proto.TypeTag, data[pos.*]) catch return false;
                pos.* += 1;
                switch (tag) {
                    .integer, .float => pos.* += 8,
                    .text, .blob => {
                        if (pos.* + 2 > data.len) return false;
                        const vlen = std.mem.readInt(u16, data[pos.*..][0..2], .big);
                        pos.* += 2 + vlen;
                    },
                    .null => {},
                }
            }
            const params_buf = data[params_start..pos.*];
            const mode: proto.QueryMode = if (mode_byte == 0x00) .query else .query_all;

            const result = server.state_machine.storage.query_raw(
                sql,
                params_buf,
                param_count,
                mode,
                rows_buf[rows_pos.*..],
            );
            if (result) |rows| {
                rows_pos.* += rows.len;
            } else {
                log.warn(
                    "prefetch SQL failed: \"{s}\" (params={d}). " ++
                        "Check param placeholders (?1, ?2) and table names.",
                    .{ sql, param_count },
                );
                // Empty row set sentinel: u16 column_count=0, u32 row_count=0.
                if (rows_pos.* + 6 <= rows_buf.len) {
                    std.mem.writeInt(u16, rows_buf[rows_pos.*..][0..2], 0, .big);
                    std.mem.writeInt(u32, rows_buf[rows_pos.* + 2 ..][0..4], 0, .big);
                    rows_pos.* += 6;
                }
            }
            return true;
        }

        /// Send handle_render CALL for an entry that completed route+prefetch.
        /// Does NOT use start_combined_request — mutation tracking is already
        /// set from parse_route_prefetch_result. Just sends the CALL and
        /// transitions to combined_pending.
        fn send_handle_render_for_entry(
            server: *Server,
            entry: *ShmDispatch.Entry,
            rows_data: []const u8,
            row_set_count: u8,
        ) void {
            assert(entry.stage == .route_prefetch_complete);
            assert(entry.operation != .root);
            const body = entry.msg.body[0..entry.body_len];

            // Build combined CALL args inline (same format as start_combined_request).
            const args_max = 1 + 16 + 2 +
                @import("../framework/http.zig").body_max +
                1 + @import("../protocol.zig").frame_max;
            var args_buf: [args_max]u8 = undefined;
            var pos: usize = 0;

            args_buf[pos] = @intFromEnum(entry.operation);
            pos += 1;
            std.mem.writeInt(u128, args_buf[pos..][0..16], entry.msg.id, .little);
            pos += 16;
            std.mem.writeInt(u16, args_buf[pos..][0..2], @intCast(body.len), .big);
            pos += 2;
            if (body.len > 0) {
                stdx.copy_disjoint(.exact, u8, args_buf[pos..][0..body.len], body);
                pos += body.len;
            }
            args_buf[pos] = row_set_count;
            pos += 1;
            if (rows_data.len > 0) {
                stdx.copy_disjoint(.exact, u8, args_buf[pos..][0..rows_data.len], rows_data);
                pos += rows_data.len;
            }

            const entry_idx = server.shm_dispatch.entry_index(entry);
            if (!server.shm_dispatch.send_call(
                server.shm_dispatch.bus orelse {
                    entry.reset();
                    return;
                },
                "handle_render",
                args_buf[0..pos],
                entry.request_id,
                entry_idx,
            )) {
                entry.reset();
                return;
            }
            entry.stage = .combined_pending;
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

        /// SHM: process completed entries — encode response and send.
        fn process_shm_completions(server: *Server) void {
            if (!App.sidecar_enabled) return;
            // Post: no stage transition should leave the handle_lock held
            // across completions — each stage either runs to completion
            // synchronously or leaves the lock untouched.
            assert(server.handle_lock == null or server.shm_dispatch.entries.len > 0);

            for (&server.shm_dispatch.entries) |*entry| {
                switch (entry.stage) {
                    .write_pending => server.execute_shm_writes(entry),
                    .route_prefetch_complete => server.process_route_prefetch_complete(entry),
                    .render_complete => server.encode_shm_response(entry),
                    else => {},
                }
            }
        }

        /// Execute sidecar writes under handle_lock. Called for
        /// entries in .write_pending stage.
        fn execute_shm_writes(server: *Server, entry: *ShmDispatch.Entry) void {
            assert(entry.stage == .write_pending);
            // Lock contention is normal: multiple sidecars finishing their
            // handle phase race for the SQLite write lock. Losing the
            // race defers commit to the next tick.
            stdx.maybe(server.handle_lock != null);
            if (server.handle_lock != null) return;

            const entry_byte_offset = @intFromPtr(entry) -
                @intFromPtr(&server.shm_dispatch.entries);
            const entry_idx = entry_byte_offset / @sizeOf(ShmDispatch.Entry);
            assert(entry_idx < server.shm_dispatch.entries.len);
            server.handle_lock = @intCast(entry_idx);

            const sm = server.state_machine;
            log.debug("shm write: mutation={} write_count={d} writes_len={d} dispatches={d}", .{
                entry.is_mutation,       entry.handle_write_count,
                entry.handle_writes.len, entry.handle_dispatch_count,
            });
            if (entry.is_mutation) sm.begin_batch();

            const wal_op_before = if (server.wal) |wal| wal.op else 0;
            shm_execute_sql_and_wal(server, entry);

            if (entry.is_mutation) sm.commit_batch();

            // Update pending index AFTER commit — derived state must not
            // advance before the transaction is durable.
            if (entry.handle_dispatch_count > 0 and wal_op_before > 0) {
                server.add_dispatches_to_pending(entry, wal_op_before);
            }
            if (entry.worker_completes_op != 0) {
                server.pending_index.resolve(entry.worker_completes_op, .completed);
            }
            server.handle_lock = null;
            server.shm_dispatch.write_committed(entry);
            server.shm_dispatch.advance();
        }

        /// Execute SQL writes and append WAL entry. Standalone helper
        /// to keep execute_shm_writes under the 70-line limit.
        fn shm_execute_sql_and_wal(server: *Server, entry: *const ShmDispatch.Entry) void {
            // Lock must be held — caller took it before calling us.
            assert(server.handle_lock != null);
            const sm = server.state_machine;
            const use_recording = entry.is_mutation and server.wal != null;

            if (entry.handle_write_count > 0) {
                var write_view = if (use_recording)
                    Storage.WriteView.init_recording(sm.storage, &server.wal_record_scratch)
                else
                    Storage.WriteView.init(sm.storage);
                execute_parsed_writes(&write_view, entry.handle_writes, entry.handle_write_count);

                if (use_recording) {
                    const recorded = if (write_view.record_buf) |buf|
                        buf[0..write_view.record_pos]
                    else
                        "";
                    shm_append_wal(server, entry, recorded, write_view.record_count);
                }
            } else if (entry.worker_completes_op != 0 and entry.is_mutation) {
                shm_append_wal(server, entry, "", 0);
            } else if (entry.handle_dispatch_count > 0 and entry.is_mutation) {
                shm_append_wal(server, entry, "", 0);
            }
        }

        /// Append a WAL entry for the given SHM dispatch entry.
        /// Handles both normal writes and worker completions.
        fn shm_append_wal(
            server: *Server,
            entry: *const ShmDispatch.Entry,
            recorded_writes: []const u8,
            record_count: u8,
        ) void {
            assert(entry.is_mutation);
            const wal = server.wal orelse return;
            if (wal.disabled) return;
            const sm = server.state_machine;

            if (entry.worker_completes_op != 0) {
                // Completing a dispatch that precedes us.
                assert(entry.worker_completes_op < wal.op);
                wal.append_completion(
                    entry.operation,
                    sm.now,
                    recorded_writes,
                    record_count,
                    entry.worker_completes_op,
                    &server.wal_scratch,
                );
            } else {
                wal.append_writes(
                    entry.operation,
                    sm.now,
                    recorded_writes,
                    record_count,
                    entry.handle_dispatches,
                    entry.handle_dispatch_count,
                    &server.wal_scratch,
                );
            }
        }

        /// Execute parsed write statements from sidecar RESULT data.
        /// Standalone with primitive args for hot-loop extraction (TB pattern).
        fn execute_parsed_writes(
            write_view: *Storage.WriteView,
            data: []const u8,
            write_count: u8,
        ) void {
            if (write_count > 0) assert(data.len > 0);
            const proto = @import("../protocol.zig");
            var dpos: usize = 0;
            for (0..write_count) |_| {
                if (dpos + 2 > data.len) break;
                const sql_len = std.mem.readInt(u16, data[dpos..][0..2], .big);
                dpos += 2;
                if (dpos + sql_len > data.len) break;
                const sql = data[dpos..][0..sql_len];
                dpos += sql_len;
                if (dpos >= data.len) break;
                const param_count = data[dpos];
                dpos += 1;
                const params_start = dpos;
                dpos = proto.skip_params(data, dpos, param_count) orelse break;
                if (!write_view.execute_raw(sql, data[params_start..dpos], param_count)) {
                    log.warn(
                        "handle SQL failed: \"{s}\" (params={d}). " ++
                            "Check table names and column types.",
                        .{ sql, param_count },
                    );
                }
            }
        }

        /// Encode SHM response and send to connection. Called for
        /// entries in .render_complete stage.
        fn encode_shm_response(server: *Server, entry: *ShmDispatch.Entry) void {
            assert(entry.stage == .render_complete);
            // Render has run (stage check above). Empty HTML on `.ok`
            // status is a valid handler choice — the always-200 +
            // HTMX-style "no swap needed" pattern. Both native and TS
            // create_product handlers do this on success: render
            // returns "" and the response body is empty by design.
            // The earlier `assert(entry.html.len > 0 or != .ok)` here
            // conflated "render didn't run" (already caught by the
            // stage check above) with "render intentionally empty"
            // (valid). Removed.

            const conn: *Connection = @ptrCast(@alignCast(entry.connection orelse {
                server.shm_dispatch.release_entry(entry);
                return;
            }));

            const sm = server.state_machine;
            const commit_result = App.encode_response(
                entry.handle_status,
                entry.html,
                &conn.send_buf,
                conn.is_datastar_request,
                entry.handle_session_action,
                entry.msg.user_id,
                false,
                false,
                sm.secret_key,
            );

            conn.keep_alive = commit_result.response.keep_alive;
            conn.set_response(commit_result.response.offset, commit_result.response.len);
            server.shm_dispatch.release_entry(entry);

            // Resume a suspended connection into the freed entry.
            if (server.suspended_head) |susp| {
                server.suspended_head = susp.active_next;
                if (server.suspended_head == null) server.suspended_tail = null;
                susp.active_next = null;
                if (susp.state == .ready) {
                    server.try_dispatch(susp);
                }
            }
        }

        /// Poll SHM for new sidecar responses and worker completions.
        /// Called every tick — cost is slot_count atomic loads + worker
        /// slot_count atomic loads. Bounded, no syscalls.
        fn poll_shm(server: *Server) void {
            if (!App.sidecar_enabled) return;
            server.shm_bus.poll_responses();
            server.worker_dispatch.poll_completions(server.state_machine.storage);
        }

        /// Shared memory frame callback — routes frames to SHM dispatch.
        /// Called by ShmBus.check_response when a new sidecar_seq is
        /// detected, and by sidecar_on_frame (Unix socket control channel).
        fn shm_on_frame(ctx: *anyopaque, _: u8, frame: []const u8) void {
            const server: *Server = @ptrCast(@alignCast(ctx));
            if (!App.sidecar_enabled) return;
            // Frames arrive only after the bus is wired and a CALL was sent.
            assert(frame.len > 0);
            server.shm_dispatch.on_frame(frame);
            server.process_shm_completions();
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
            for (&server.pipeline_slots, 0..) |*slot, si| {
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
        pub fn wire_sidecar(
            server: *Server,
            allocator: std.mem.Allocator,
            sidecar_path: ?[]const u8,
        ) !void {
            if (!App.sidecar_enabled) return;
            // Pre: wire runs once, after init, before tick. Handlers haven't
            // been bound to connection indices yet.
            comptime assert(App.sidecar_count > 0);
            for (&server.handlers, 0..) |*handler, i| {
                handler.connection_index = @intCast(i % App.sidecar_count);
            }
            // Wire SHM dispatch — shared memory is the sole transport.
            const pid = @as(u32, @intCast(std.c.getpid()));
            var shm_name_buf: [64]u8 = undefined;
            const shm_name = std.fmt.bufPrint(&shm_name_buf, "tiger-{d}", .{pid}) catch "tiger-shm";
            try server.shm_bus.create(shm_name, shm_on_frame, @ptrCast(server));
            server.shm_dispatch.bus = &server.shm_bus;
            server.shm_bus.set_ready();
            log.info("shm transport: {s}", .{shm_name});
            // Worker SHM — separate region for background dispatch.
            var worker_shm_buf: [64]u8 = undefined;
            const worker_shm_name = std.fmt.bufPrint(
                &worker_shm_buf,
                "tiger-{d}-workers",
                .{pid},
            ) catch "tiger-shm-workers";
            try server.worker_dispatch.create(worker_shm_name);
            log.info("worker shm transport: {s}", .{worker_shm_name});
            server.shm_dispatch.connection_index = 0;
            try server.sidecar_bus.init_pool(
                allocator,
                server.io,
                @ptrCast(server),
                sidecar_on_frame,
                sidecar_on_close,
            );
            if (sidecar_path) |path| {
                server.sidecar_bus.start_listener(path);
            }
        }

        /// Test-only: wire sidecar with anonymous mmap (no /dev/shm).
        /// Used by sim_sidecar.zig to avoid filesystem dependencies.
        pub fn wire_sidecar_test(server: *Server, allocator: std.mem.Allocator) !void {
            if (!App.sidecar_enabled) return;
            comptime assert(App.sidecar_count > 0);
            for (&server.handlers, 0..) |*handler, i| {
                handler.connection_index = @intCast(i % App.sidecar_count);
            }
            server.shm_bus.create_test(shm_on_frame, @ptrCast(server));
            server.shm_dispatch.bus = &server.shm_bus;
            server.shm_bus.set_ready();
            server.worker_dispatch = WorkerDispatch.init_test();
            server.shm_dispatch.connection_index = 0;
            try server.sidecar_bus.init_pool(
                allocator,
                server.io,
                @ptrCast(server),
                sidecar_on_frame,
                sidecar_on_close,
            );
        }

        pub fn deinit(server: *Server, allocator: std.mem.Allocator) void {
            assert(server.connections.len == connections_max);
            if (App.sidecar_enabled) {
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
            server.* = undefined;
        }

        /// One tick of the server. Periodic work only — no connection
        /// scanning. TB pattern: callbacks drive request processing
        /// (recv_callback → dispatch → send). The tick handles:
        ///
        /// 1. Accept new connections (drain pending)
        /// 2. Update wall-clock time
        /// 3. Resume suspended connections (no-slot retry)
        /// 4. Wake handle_lock waiters
        /// 5. Sidecar response timeout (scans pipeline_slots_max only)
        /// 6. Metrics emission
        pub fn tick(server: *Server) void {
            assert(server.listen_fd > 0);
            server.tick_count +%= 1;
            server.time.tick();
            defer if (constants.verify) server.invariants();

            if (App.sidecar_enabled) {
                server.sidecar_bus.tick_connections();
                server.sidecar_bus.tick_accept();
            }
            server.maybe_accept();
            server.update_time();
            // Resume suspended connections when slots are free. Busy faults
            // suspend connections after pipeline_reset, so they need a tick-
            // driven retry. Cost is O(pipeline_slots_max) per tick, not O(N
            // connections) — bounded by the slot array scan in try_dispatch.
            if (server.suspended_head != null) server.resume_suspended();
            server.wake_handle_waiters();
            if (App.sidecar_enabled) server.timeout_sidecar_response();
            server.poll_shm();
            server.process_shm_completions();
            if (App.sidecar_enabled) {
                server.dispatch_pending_workers();
                server.process_worker_completions();
                server.check_worker_deadlines();
            }
            server.log_metrics();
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
        fn find_free_slot(server: *Server) ?*PipelineSlot {
            comptime assert(pipeline_slots_max > 0);
            if (!App.sidecar_enabled) {
                const slot = &server.pipeline_slots[0];
                return if (slot.stage == .idle) slot else null;
            }
            assert(server.next_slot < pipeline_slots_max);
            // Round-robin: start from next_slot to distribute evenly.
            var i: u8 = 0;
            while (i < pipeline_slots_max) : (i += 1) {
                const idx = (server.next_slot +% i) % pipeline_slots_max;
                const slot = &server.pipeline_slots[idx];
                const conn_idx = idx % App.sidecar_count;
                if (slot.stage == .idle and server.sidecar_connections_ready[conn_idx]) {
                    server.next_slot = (idx +% 1) % pipeline_slots_max;
                    return slot;
                }
            }
            return null;
        }

        /// Wake slots waiting for the handle lock. Called from tick
        /// after process_inbox. Each woken slot's dispatch is a
        /// separate top-level call — no re-entrancy, no pointer
        /// corruption. Handle is synchronous: acquire lock, write,
        /// release, continue to render. After each dispatch, the
        /// lock is free for the next waiter.
        fn wake_handle_waiters(server: *Server) void {
            // Invariant: wake_handle_waiters runs between dispatches, so
            // we should not be mid-dispatch when waking. Server-level
            // guard per Decision A.
            assert(!server.commit_dispatch_entered);
            for (&server.pipeline_slots) |*slot| {
                // Same lock-contention non-determinism as commit_execute_writes
                // — explicit because reviewers naturally read this as "if
                // we lost the lock, drop the work" but actually the slot
                // stays in handle_wait/execute_writes and re-enters next
                // tick.
                stdx.maybe(server.handle_lock != null);
                if (server.handle_lock != null) return;
                // Per A/A/A audit Q-B: both .handle_wait (native) and
                // .execute_writes (sidecar) stall on handle_lock. Wake
                // either; commit_dispatch's loop will retry the
                // appropriate commit_* helper, which acquires the lock
                // on entry.
                switch (slot.stage) {
                    .handle_wait => {
                        slot.stage = .handle;
                        server.commit_dispatch(slot);
                    },
                    .execute_writes => {
                        server.commit_dispatch(slot);
                    },
                    else => {},
                }
            }
        }

        /// Whether a connection is already assigned to a pipeline slot.
        /// Prevents dispatching the same connection to multiple slots
        /// (the connection stays .ready during async dispatch).
        fn connection_dispatched(server: *const Server, conn: *const Connection) bool {
            // A closed connection should never still appear on a slot —
            // on_connection_close resets the slot.
            assert(conn.state != .free);
            for (&server.pipeline_slots) |*slot| {
                if (slot.stage != .idle and slot.connection == conn) return true;
            }
            return false;
        }

        /// Whether any pipeline slot is currently active (non-idle).
        fn any_slot_active(server: *const Server) bool {
            comptime assert(pipeline_slots_max > 0);
            for (&server.pipeline_slots) |*slot| {
                if (slot.stage != .idle) return true;
            }
            return false;
        }

        /// Derive slot index from pointer. Slot index = position in
        /// pipeline_slots array = paired bus connection index.
        /// No mapping table. Direct pairing by array position.
        /// Do NOT add a routing table — the index IS the route.
        fn slot_index(server: *const Server, slot: *const PipelineSlot) u8 {
            const base = @intFromPtr(&server.pipeline_slots[0]);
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
        /// The `.idle`, `.handle_wait`, `.handle_pending`, and
        /// `.route_prefetch_pending` stages exit immediately and never
        /// consume an iteration — they're cross-tick stalls awaiting
        /// `commit_dispatch_resume`. If the loop exceeds the bound it
        /// means a helper made a backward jump or infinite cycle —
        /// crash (`unreachable`).
        ///
        /// **Server-level re-entrancy guard** per Decision A
        /// (`docs/plans/runtime-topology.md`):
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
                    .idle,
                    .handle_wait,
                    .handle_pending,
                    .route_prefetch_pending,
                    => return,
                    .route => server.commit_route(slot),
                    .prefetch => server.commit_prefetch(slot),
                    .handle => server.commit_handle(slot),
                    // Sidecar-only stages: gated so the helpers don't
                    // instantiate in non-sidecar builds (they reference
                    // slot.sidecar fields that only exist when
                    // App.sidecar_enabled). Non-sidecar slots cannot
                    // reach these stages — only the sidecar dispatch
                    // entry sets them.
                    .execute_route_prefetch => if (App.sidecar_enabled)
                        server.commit_execute_route_prefetch(slot)
                    else
                        unreachable,
                    .execute_writes => if (App.sidecar_enabled)
                        server.commit_execute_writes(slot)
                    else
                        unreachable,
                    .render => server.commit_render(slot),
                };
                if (!advance) return;
            }
            unreachable; // loop bound exceeded — pipeline bug
        }

        /// Resume `commit_dispatch` from an async callback (e.g.
        /// `on_frame` after a sidecar RESULT). Diverges from TB's
        /// `commit_dispatch_resume` (vsr/replica.zig:4544-4545):
        /// TB asserts `_entered` is held across the async interval
        /// because TB has serial commits. We have N concurrent slot
        /// pipelines, so `_entered` is per-stack-frame (always cleared
        /// on dispatch exit). `_resume` is just a re-entry that
        /// distinguishes callback-driven re-entries from fresh
        /// dispatches for tracing — it forwards to `commit_dispatch`
        /// which sets/clears `_entered` itself.
        ///
        /// Substep 2.3a lands this primitive; substep 2.3b's
        /// migration commit wires `on_frame` to call it after parsing
        /// a sidecar RESULT into `slot.sidecar.*`. The comptime
        /// self-ref below satisfies tidy's dead-code detector during
        /// the migration window — removed when the caller lands.
        fn commit_dispatch_resume(server: *Server, slot: *PipelineSlot) void {
            assert(slot.stage != .idle);
            server.commit_dispatch(slot);
        }
        comptime {
            // TODO(2.3b-3): remove once on_frame's slot-based rewrite
            // calls commit_dispatch_resume directly. See memory entry
            // `feedback_tidy_dead_code_blocks_primitive_first_discipline`.
            _ = &commit_dispatch_resume;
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
            const conn = server.suspended_head orelse return;
            server.suspended_head = conn.active_next;
            if (server.suspended_head == null) server.suspended_tail = null;
            conn.active_next = null;
            if (conn.state == .ready) {
                server.try_dispatch(conn);
            }
        }

        /// Route: parse HTTP and resolve to a typed Message. On unmapped
        /// request, synthesize an error response and close. (The 503
        /// "sidecar not connected" case is handled in process_inbox
        /// before the pipeline starts.)
        fn commit_route(server: *Server, slot: *PipelineSlot) bool {
            assert(slot.stage == .route);
            assert(slot.msg == null); // route hasn't produced one yet
            const conn = slot.connection orelse return false;
            assert(conn.state == .ready);
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];

            const parsed = switch (http.parse_request(conn.recv_buf[0..conn.recv_pos])) {
                .complete => |p| p,
                .incomplete, .invalid => unreachable,
            };
            conn.is_datastar_request = parsed.is_datastar_request;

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
            assert(slot.stage == .prefetch);
            assert(slot.msg != null); // route produced a message
            const sm = server.state_machine;
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];
            const msg = slot.msg.?;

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
            const sm = server.state_machine;
            const idx = server.slot_index(slot);
            const handler = &server.handlers[idx];
            const msg = slot.msg.?;

            assert(slot.cache != null);
            assert(slot.identity != null);
            assert(slot.pipeline_resp == null);

            const is_mutation = msg.operation.is_mutation();
            if (is_mutation) {
                if (server.handle_lock) |_| {
                    slot.stage = .handle_wait;
                    return false;
                }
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

            const handle_result = handler.handler_execute(slot.cache.?, msg, fw, &write_view);

            if (is_mutation) {
                server.append_writes_to_wal(msg.operation, sm.now, &write_view);
                sm.commit_batch();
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

        /// Append recorded SQL writes from a mutation handler into the
        /// WAL. No-op if the WAL is absent or disabled (sim tests).
        fn append_writes_to_wal(
            server: *Server,
            operation: App.Operation,
            now: i64,
            write_view: *const Storage.WriteView,
        ) void {
            assert(operation.is_mutation());
            assert(now >= 0);
            const wal = server.wal orelse return;
            if (wal.disabled) return;
            wal.append_writes(
                operation,
                now,
                if (write_view.record_buf) |buf| buf[0..write_view.record_pos] else "",
                write_view.record_count,
                "", // no worker dispatches on the native pipeline
                0,
                &server.wal_scratch,
            );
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
            if (App.sidecar_enabled) return server.commit_render_sidecar(slot);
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
        // (shm_on_frame, post-flip) decides. Parse-failure mode: set
        // handle_status = .storage_error so the .execute_writes stage
        // becomes a no-op write that still renders the error.
        //
        // Self-refs at the bottom of this section satisfy tidy's dead-
        // code detector during the 2.3b-1 → 2.3b-3 migration window.
        // Removed when the dispatch flip lands.
        // =============================================================

        fn parse_combined_result_into_slot(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) void {
            comptime assert(App.sidecar_enabled);
            assert(slot.stage == .handle_pending);
            _ = server; // mutation watermark unaffected by parse alone

            const header_end = parse_combined_header_into_slot(slot, data) orelse {
                slot.sidecar.handle_status = .storage_error;
                return;
            };

            var pos = header_end;
            var buf_pos: u16 = 0;
            pos += copy_writes_section_into_slot(slot, data[pos..], &buf_pos);
            pos += copy_dispatches_section_into_slot(slot, data[pos..], &buf_pos);
            copy_html_remainder_into_slot(slot, data[pos..], buf_pos);
        }

        /// Parse the fixed-prefix header of a combined RESULT into the
        /// slot: status, session_action, write_count. Returns the byte
        /// offset past the header, or null if the frame is malformed.
        fn parse_combined_header_into_slot(slot: *PipelineSlot, data: []const u8) ?usize {
            comptime assert(App.sidecar_enabled);
            const protocol = @import("../protocol.zig");
            if (data.len < protocol.handle_result_min_size) return null;

            var pos: usize = 0;
            const status_len = std.mem.readInt(u16, data[pos..][0..2], .big);
            pos += 2;
            // +3 for session_action, write_count, dispatch_count.
            if (pos + status_len + 3 > data.len) return null;
            assert(pos + status_len <= data.len);

            const status_slice = data[pos..][0..status_len];
            slot.sidecar.handle_status = msg_types.Status.from_string(status_slice) orelse blk: {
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

        /// Copy SQL-writes section from RESULT into slot.sidecar.handle_buf.
        /// Returns bytes consumed from input; advances *buf_pos by bytes
        /// appended to handle_buf. Stores offset+len into slot.sidecar.
        fn copy_writes_section_into_slot(
            slot: *PipelineSlot,
            write_data: []const u8,
            buf_pos: *u16,
        ) usize {
            comptime assert(App.sidecar_enabled);
            const protocol = @import("../protocol.zig");
            if (slot.sidecar.handle_write_count == 0) {
                slot.sidecar.handle_writes_offset = 0;
                slot.sidecar.handle_writes_len = 0;
                return 0;
            }

            var wpos: usize = 0;
            for (0..slot.sidecar.handle_write_count) |_| {
                if (wpos + 2 > write_data.len) break;
                const sql_len = std.mem.readInt(u16, write_data[wpos..][0..2], .big);
                wpos += 2;
                if (wpos + sql_len > write_data.len) break;
                wpos += sql_len;
                if (wpos >= write_data.len) break;
                const param_count = write_data[wpos];
                wpos += 1;
                wpos = protocol.skip_params(write_data, wpos, param_count) orelse break;
            }

            const writes_len = wpos;
            assert(writes_len <= write_data.len);
            const handle_buf = &slot.sidecar.handle_buf;
            const buf_start: usize = buf_pos.*;
            const copy_len = @min(writes_len, handle_buf.len - buf_start);
            stdx.copy_disjoint(
                .exact,
                u8,
                handle_buf[buf_start..][0..copy_len],
                write_data[0..copy_len],
            );
            slot.sidecar.handle_writes_offset = @intCast(buf_start);
            slot.sidecar.handle_writes_len = @intCast(copy_len);
            buf_pos.* = @intCast(buf_start + copy_len);
            return writes_len;
        }

        /// Copy dispatch section. Returns bytes consumed; advances *buf_pos.
        fn copy_dispatches_section_into_slot(
            slot: *PipelineSlot,
            dispatch_data: []const u8,
            buf_pos: *u16,
        ) usize {
            comptime assert(App.sidecar_enabled);
            if (dispatch_data.len == 0) {
                slot.sidecar.handle_dispatch_count = 0;
                slot.sidecar.handle_dispatches_offset = 0;
                slot.sidecar.handle_dispatches_len = 0;
                return 0;
            }

            slot.sidecar.handle_dispatch_count = dispatch_data[0];
            if (slot.sidecar.handle_dispatch_count == 0) {
                slot.sidecar.handle_dispatches_offset = 0;
                slot.sidecar.handle_dispatches_len = 0;
                return 1;
            }

            const pd = @import("pending_dispatch.zig");
            const body = dispatch_data[1..];
            var dpos: usize = 0;
            for (0..slot.sidecar.handle_dispatch_count) |_| {
                _ = pd.parse_one_dispatch(body, &dpos) orelse break;
            }

            const handle_buf = &slot.sidecar.handle_buf;
            const buf_start: usize = buf_pos.*;
            assert(buf_start <= handle_buf.len);
            const dispatches_len = dpos;
            const dcopy_len = @min(dispatches_len, handle_buf.len - buf_start);
            stdx.copy_disjoint(
                .exact,
                u8,
                handle_buf[buf_start..][0..dcopy_len],
                body[0..dcopy_len],
            );
            slot.sidecar.handle_dispatches_offset = @intCast(buf_start);
            slot.sidecar.handle_dispatches_len = @intCast(dcopy_len);
            buf_pos.* = @intCast(buf_start + dcopy_len);
            return 1 + dispatches_len;
        }

        /// Copy trailing HTML payload into slot.sidecar.handle_buf after
        /// writes + dispatches. Stores offset+len into slot.sidecar so
        /// commit_render's sidecar arm reads via slot.sidecar.html().
        fn copy_html_remainder_into_slot(
            slot: *PipelineSlot,
            html_data: []const u8,
            buf_pos: u16,
        ) void {
            comptime assert(App.sidecar_enabled);
            const handle_buf = &slot.sidecar.handle_buf;
            const buf_start: usize = buf_pos;
            assert(buf_start <= handle_buf.len);
            const html_len = @min(html_data.len, handle_buf.len - buf_start);
            if (html_len > 0) {
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    handle_buf[buf_start..][0..html_len],
                    html_data[0..html_len],
                );
            }
            slot.sidecar.html_offset = @intCast(buf_start);
            slot.sidecar.html_len = @intCast(html_len);
            assert(buf_start + html_len <= handle_buf.len);
        }

        /// Parse 2-RT route+prefetch RESULT into slot. Format:
        ///   [operation:1][id:16 LE][body_len:2 BE][body]
        ///   [query_count:1][queries...][key_count:1][keys...]
        /// On success populates slot.msg, slot.sidecar.{operation,
        /// body_len, sequence, is_mutation, route_buf, route_len},
        /// and updates server mutation watermarks for mutations.
        /// On failure, leaves slot in a state the caller treats as
        /// cancellation.
        fn parse_route_prefetch_result_into_slot(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) bool {
            comptime assert(App.sidecar_enabled);
            assert(slot.stage == .route_prefetch_pending);

            if (data.len < 20) return false;

            var pos: usize = 0;
            const op = std.meta.intToEnum(msg_types.Operation, data[pos]) catch {
                return false;
            };
            pos += 1;
            if (op == .root) return false;

            slot.sidecar.operation = op;
            var msg = std.mem.zeroes(App.Message);
            msg.operation = op;
            msg.id = std.mem.readInt(u128, data[pos..][0..16], .little);
            pos += 16;
            assert(pos == 17);

            const body_len = std.mem.readInt(u16, data[pos..][0..2], .big);
            pos += 2;
            if (pos + body_len > data.len) return false;
            assert(pos + body_len <= data.len);

            const body_max = @import("../message.zig").body_max;
            if (body_len > 0 and body_len <= body_max) {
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

            // Store remaining (SQL declarations + keys) in route_buf.
            const remaining = data[pos..];
            const route_buf = &slot.sidecar.route_buf;
            const copy_len = @min(remaining.len, route_buf.len);
            if (remaining.len > route_buf.len) {
                log.warn(
                    "route_prefetch: SQL declarations truncated: {d} > route_buf {d}",
                    .{ remaining.len, route_buf.len },
                );
            }
            stdx.copy_disjoint(.exact, u8, route_buf[0..copy_len], remaining[0..copy_len]);
            slot.sidecar.route_len = @intCast(copy_len);
            assert(slot.sidecar.route_len <= route_buf.len);

            slot.sidecar.sequence = server.sidecar_next_sequence;
            server.sidecar_next_sequence +%= 1;
            slot.sidecar.is_mutation = op.is_mutation();
            if (slot.sidecar.is_mutation) {
                server.sidecar_pending_mutation_count += 1;
                if (slot.sidecar.sequence < server.sidecar_lowest_pending_mutation_seq) {
                    server.sidecar_lowest_pending_mutation_seq = slot.sidecar.sequence;
                }
            }
            return true;
        }

        /// Recompute server.sidecar_lowest_pending_mutation_seq across
        /// all pipeline slots in mutation-pending stages. Called after
        /// a mutation slot's stage transitions out of pending or
        /// after slot reset on error/disconnect. Mirrors today's
        /// SidecarDispatch.recompute_lowest_pending_mutation but
        /// iterates pipeline_slots.
        fn recompute_sidecar_lowest_pending_mutation(server: *Server) void {
            comptime assert(App.sidecar_enabled);
            var lowest: u32 = std.math.maxInt(u32);
            for (&server.pipeline_slots) |*s| {
                switch (s.stage) {
                    .handle_pending,
                    .route_prefetch_pending,
                    .execute_route_prefetch,
                    .execute_writes,
                    => {},
                    else => continue,
                }
                if (!s.sidecar.is_mutation) continue;
                if (s.sidecar.sequence < lowest) lowest = s.sidecar.sequence;
            }
            server.sidecar_lowest_pending_mutation_seq = lowest;
        }

        // =============================================================
        // Slot-based stage helpers (substep 2.3b-2)
        //
        // Translations of execute_shm_writes, process_route_prefetch_complete,
        // and encode_shm_response onto *PipelineSlot. These are dead code
        // until 2.3b-3 wires them into the commit_dispatch loop and
        // shm_on_frame; self-refs at the bottom satisfy tidy.
        // =============================================================

        /// Find a pipeline slot whose sidecar request_id matches.
        /// Used by shm_on_frame (post-flip) to route a RESULT to its
        /// slot. Returns null if no slot is in a callback-pending stage
        /// with the given request_id.
        fn find_slot_by_request_id(server: *Server, request_id: u32) ?*PipelineSlot {
            comptime assert(App.sidecar_enabled);
            for (&server.pipeline_slots) |*slot| {
                switch (slot.stage) {
                    .handle_pending, .route_prefetch_pending => {},
                    else => continue,
                }
                if (slot.sidecar.request_id == request_id) return slot;
            }
            return null;
        }

        /// Execute parsed sidecar writes under handle_lock, append WAL,
        /// resolve worker dispatches, transition to .render. Mirrors
        /// today's execute_shm_writes (server.zig). On lock contention,
        /// stays in .execute_writes — woken by wake_handle_waiters once
        /// the lock frees (per A/A/A audit Q-B).
        fn commit_execute_writes(server: *Server, slot: *PipelineSlot) bool {
            comptime assert(App.sidecar_enabled);
            assert(slot.stage == .execute_writes);
            // Lock contention is normal: multiple sidecar slots finishing
            // their handle phase race for the SQLite write lock. Losing
            // the race defers commit; the slot stays in .execute_writes
            // and wake_handle_waiters re-enters once the lock is free.
            stdx.maybe(server.handle_lock != null);
            if (server.handle_lock != null) return false;

            const idx = server.slot_index(slot);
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
            slot_execute_sql_and_wal(server, slot);

            if (slot.sidecar.is_mutation) sm.commit_batch();

            // Update pending index AFTER commit — derived state must
            // not advance before the transaction is durable.
            if (slot.sidecar.handle_dispatch_count > 0 and wal_op_before > 0) {
                server.add_slot_dispatches_to_pending(slot, wal_op_before);
            }
            if (slot.sidecar.worker_completes_op != 0) {
                server.pending_index.resolve(slot.sidecar.worker_completes_op, .completed);
            }
            server.handle_lock = null;

            // Mirror SidecarDispatch.write_committed: bump committed seq
            // + decrement pending count + recompute watermark.
            if (slot.sidecar.is_mutation) {
                server.sidecar_last_committed_mutation_seq = @max(
                    server.sidecar_last_committed_mutation_seq,
                    slot.sidecar.sequence,
                );
                assert(server.sidecar_pending_mutation_count > 0);
                server.sidecar_pending_mutation_count -= 1;
                server.recompute_sidecar_lowest_pending_mutation();
            }

            slot.stage = .render;
            return true;
        }

        /// Execute SQL writes + append WAL for a slot. Standalone helper
        /// to keep commit_execute_writes under the 70-line limit.
        fn slot_execute_sql_and_wal(server: *Server, slot: *PipelineSlot) void {
            comptime assert(App.sidecar_enabled);
            assert(server.handle_lock != null);
            const sm = server.state_machine;
            const use_recording = slot.sidecar.is_mutation and server.wal != null;

            if (slot.sidecar.handle_write_count > 0) {
                var write_view = if (use_recording)
                    Storage.WriteView.init_recording(sm.storage, &server.wal_record_scratch)
                else
                    Storage.WriteView.init(sm.storage);
                execute_parsed_writes(
                    &write_view,
                    slot.sidecar.handle_writes(),
                    slot.sidecar.handle_write_count,
                );

                if (use_recording) {
                    const recorded = if (write_view.record_buf) |buf|
                        buf[0..write_view.record_pos]
                    else
                        "";
                    slot_append_wal(server, slot, recorded, write_view.record_count);
                }
            } else if (slot.sidecar.worker_completes_op != 0 and slot.sidecar.is_mutation) {
                slot_append_wal(server, slot, "", 0);
            } else if (slot.sidecar.handle_dispatch_count > 0 and slot.sidecar.is_mutation) {
                slot_append_wal(server, slot, "", 0);
            }
        }

        /// Append a WAL entry for a slot. Handles normal writes vs
        /// worker completions. Mirrors shm_append_wal but reads
        /// slot.sidecar.* instead of entry.*.
        fn slot_append_wal(
            server: *Server,
            slot: *PipelineSlot,
            recorded_writes: []const u8,
            record_count: u8,
        ) void {
            comptime assert(App.sidecar_enabled);
            assert(slot.sidecar.is_mutation);
            const wal = server.wal orelse return;
            if (wal.disabled) return;
            const sm = server.state_machine;

            if (slot.sidecar.worker_completes_op != 0) {
                assert(slot.sidecar.worker_completes_op < wal.op);
                wal.append_completion(
                    slot.sidecar.operation,
                    sm.now,
                    recorded_writes,
                    record_count,
                    slot.sidecar.worker_completes_op,
                    &server.wal_scratch,
                );
            } else {
                wal.append_writes(
                    slot.sidecar.operation,
                    sm.now,
                    recorded_writes,
                    record_count,
                    slot.sidecar.handle_dispatches(),
                    slot.sidecar.handle_dispatch_count,
                    &server.wal_scratch,
                );
            }
        }

        /// Slot-based variant of add_dispatches_to_pending. Iterates
        /// the dispatches encoded in slot.sidecar.handle_dispatches()
        /// and inserts them into the pending index.
        fn add_slot_dispatches_to_pending(
            server: *Server,
            slot: *const PipelineSlot,
            wal_op: u64,
        ) void {
            comptime assert(App.sidecar_enabled);
            assert(wal_op > 0);
            assert(slot.sidecar.handle_dispatch_count > 0);
            const pd = @import("pending_dispatch.zig");
            const dispatches = slot.sidecar.handle_dispatches();
            var dpos: usize = 0;
            for (0..slot.sidecar.handle_dispatch_count) |_| {
                const parsed = pd.parse_one_dispatch(dispatches, &dpos) orelse break;
                const Operation = @import("../message.zig").Operation;
                const worker_op = Operation.from_string(parsed.name) orelse {
                    log.warn(
                        "unknown worker operation '{s}', dropping dispatch",
                        .{parsed.name},
                    );
                    continue;
                };
                var dispatch = pd.PendingDispatch{
                    .op = wal_op,
                    .operation = @intFromEnum(worker_op),
                    .name = undefined,
                    .name_len = @intCast(parsed.name.len),
                    .args = undefined,
                    .args_len = @intCast(parsed.args.len),
                    .dispatched_at = server.state_machine.now,
                    .state = .pending,
                };
                stdx.copy_disjoint(.exact, u8, dispatch.name[0..parsed.name.len], parsed.name);
                stdx.copy_disjoint(.exact, u8, dispatch.args[0..parsed.args.len], parsed.args);
                if (!server.pending_index.add(dispatch)) {
                    log.warn(
                        "pending index full or duplicate, dropping dispatch op={d}",
                        .{wal_op},
                    );
                    break;
                }
            }
        }

        /// 2-RT: execute SQL declarations from route_prefetch result,
        /// serialize row sets, send handle_render CALL. Replaces
        /// process_route_prefetch_complete + send_handle_render_for_entry.
        /// Returns false (waits for RESULT — exits dispatch loop).
        fn commit_execute_route_prefetch(server: *Server, slot: *PipelineSlot) bool {
            comptime assert(App.sidecar_enabled);
            assert(slot.stage == .execute_route_prefetch);
            assert(slot.msg != null);
            const proto = @import("../protocol.zig");
            const data = slot.sidecar.route_buf[0..slot.sidecar.route_len];

            var rows_buf: [proto.frame_max]u8 = undefined;
            var rows_pos: usize = 0;
            var query_count: u8 = 0;
            if (data.len > 0) {
                var pos: usize = 0;
                query_count = data[pos];
                pos += 1;
                for (0..query_count) |_| {
                    if (!server.execute_prefetch_query(data, &pos, &rows_buf, &rows_pos)) break;
                }
            }
            return server.send_handle_render_for_slot(
                slot,
                rows_buf[0..rows_pos],
                query_count,
            );
        }

        /// Send handle_render CALL for a slot whose route+prefetch
        /// completed. Bumps request_id, sends, transitions to
        /// .handle_pending. On send failure: synthesize a 503 and
        /// reset the slot. Returns false in both cases — terminal
        /// or awaiting callback, the dispatch loop exits either way.
        fn send_handle_render_for_slot(
            server: *Server,
            slot: *PipelineSlot,
            rows_data: []const u8,
            row_set_count: u8,
        ) bool {
            comptime assert(App.sidecar_enabled);
            const msg = slot.msg.?;
            assert(msg.operation != .root);
            const body = msg.body[0..slot.sidecar.body_len];

            // Build combined CALL args inline. Format:
            // [operation:1][id:16 LE][body_len:2 BE][body]
            // [row_set_count:1][rows...]
            const args_max = 1 + 16 + 2 +
                @import("http.zig").body_max +
                1 + @import("../protocol.zig").frame_max;
            var args_buf: [args_max]u8 = undefined;
            var pos: usize = 0;

            args_buf[pos] = @intFromEnum(msg.operation);
            pos += 1;
            std.mem.writeInt(u128, args_buf[pos..][0..16], msg.id, .little);
            pos += 16;
            std.mem.writeInt(u16, args_buf[pos..][0..2], @intCast(body.len), .big);
            pos += 2;
            if (body.len > 0) {
                stdx.copy_disjoint(.exact, u8, args_buf[pos..][0..body.len], body);
                pos += body.len;
            }
            args_buf[pos] = row_set_count;
            pos += 1;
            if (rows_data.len > 0) {
                stdx.copy_disjoint(.exact, u8, args_buf[pos..][0..rows_data.len], rows_data);
                pos += rows_data.len;
            }

            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const slot_idx = server.slot_index(slot);

            const bus = server.shm_dispatch.bus orelse {
                cancel_slot_with_503(server, slot);
                return false;
            };
            if (!server.shm_dispatch.send_call(
                bus,
                "handle_render",
                args_buf[0..pos],
                request_id,
                slot_idx,
            )) {
                cancel_slot_with_503(server, slot);
                return false;
            }
            slot.sidecar.request_id = request_id;
            slot.stage = .handle_pending;
            return false;
        }

        /// Cancel a slot with a 503 response. If the slot has no
        /// connection (worker completion), just reset.
        fn cancel_slot_with_503(server: *Server, slot: *PipelineSlot) void {
            comptime assert(App.sidecar_enabled);
            // Mutation watermark cleanup if slot was a mutation.
            if (slot.sidecar.is_mutation) {
                switch (slot.stage) {
                    .handle_pending,
                    .route_prefetch_pending,
                    .execute_route_prefetch,
                    .execute_writes,
                    => {
                        assert(server.sidecar_pending_mutation_count > 0);
                        server.sidecar_pending_mutation_count -= 1;
                        server.recompute_sidecar_lowest_pending_mutation();
                    },
                    else => {},
                }
            }
            if (slot.connection) |conn| {
                if (conn.state == .ready) {
                    const resp = sidecar_unavailable_response(conn);
                    conn.keep_alive = false;
                    conn.set_response(resp.offset, resp.len);
                }
            }
            assert(server.commit_dispatch_entered or
                slot.stage == .handle_pending or
                slot.stage == .route_prefetch_pending);
            // commit_dispatch_completed is set by the caller when
            // appropriate — this helper only handles the response and
            // mutation watermark; reset is the caller's job to keep
            // the dispatch defer's pair-assertion clean.
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
        }

        /// Sidecar render arm: write response from slot.sidecar.* into
        /// conn.send_buf. Replaces encode_shm_response. Per A/A/A audit
        /// Q3: html lives at slot.sidecar.html() (slice into stable
        /// handle_buf); pass directly to App.encode_response with no
        /// intermediate render_buf. Per Q2: read status/session_action/
        /// user_id from slot.sidecar/slot.msg directly — no
        /// PipelineResponse materialization.
        fn commit_render_sidecar(server: *Server, slot: *PipelineSlot) bool {
            comptime assert(App.sidecar_enabled);
            assert(slot.stage == .render);

            const conn_opt = slot.connection;
            if (conn_opt == null) {
                // Worker completion — no HTTP response to deliver.
                assert(server.commit_dispatch_entered);
                server.commit_dispatch_completed = true;
                server.pipeline_reset(slot);
                return false;
            }
            const conn = conn_opt.?;
            const sm = server.state_machine;
            const msg = slot.msg.?;
            const html = slot.sidecar.html();

            const commit_result = App.encode_response(
                slot.sidecar.handle_status,
                html,
                &conn.send_buf,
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
            conn.set_response(commit_result.response.offset, commit_result.response.len);

            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            return false;
        }

        comptime {
            // 2.3b-3a: stage helpers (commit_execute_writes,
            // commit_execute_route_prefetch, commit_render_sidecar)
            // and downstream helpers are reachable through
            // commit_dispatch's switch and commit_render's arm.
            // The parsers + find_slot_by_request_id are still
            // unreachable until 2.3b-3b wires shm_on_frame.
            if (App.sidecar_enabled) {
                _ = &parse_combined_result_into_slot;
                _ = &parse_route_prefetch_result_into_slot;
                _ = &find_slot_by_request_id;
            }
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
            if (server.handle_lock) |lock_holder| {
                assert(lock_holder != idx);
            }
            server.handlers[idx].reset_handler_state();
            slot.reset();
            // Post: the slot is idle and available to find_free_slot.
            assert(slot.stage == .idle);
            // Eager suspended-drain runs from `commit_dispatch`'s
            // defer (per Decision A — server-level guard cleared
            // there).
        }

        // =============================================================
        // Sidecar bus callbacks — only compiled when sidecar_enabled.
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
        /// - Before handshake: expects READY frame. Validates version.
        ///   Marks connection ready.
        /// - After handshake: routes to connection's paired handler.
        pub fn sidecar_on_frame(ctx: *anyopaque, connection_index: u8, frame: []const u8) void {
            if (!App.sidecar_enabled) unreachable;
            assert(connection_index < App.sidecar_count);
            assert(frame.len > 0);
            const server: *Server = @ptrCast(@alignCast(ctx));

            if (!server.sidecar_connections_ready[connection_index]) {
                // Per-connection READY handshake. Each connection
                // validates independently.
                const protocol = @import("../protocol.zig");
                const ready = protocol.parse_ready_frame(frame) orelse {
                    log.warn(
                        "sidecar: invalid READY frame on slot {d}, terminating",
                        .{connection_index},
                    );
                    server.sidecar_bus.terminate_connection(connection_index);
                    return;
                };
                const proto = @import("../protocol.zig");
                if (ready.version != proto.protocol_version) {
                    log.warn("sidecar: version mismatch: expected {d}, got {d}", .{
                        proto.protocol_version, ready.version,
                    });
                    server.sidecar_bus.terminate_connection(connection_index);
                    return;
                }
                server.sidecar_connections_ready[connection_index] = true;
                log.info(
                    "sidecar: slot {d} ready (version={d})",
                    .{ connection_index, ready.version },
                );
                return;
            }

            // SHM dispatch — route frame to dispatch module.
            server.shm_dispatch.on_frame(frame);
            server.process_shm_completions();
        }

        /// Called when the sidecar bus connection closes.
        ///
        /// Stage-aware recovery: entries that haven't committed get 503.
        /// Entries whose writes already committed to SQLite get 200
        /// (fallback or actual HTML). This preserves the invariant:
        /// if the database was mutated, the client sees success.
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
            if (!App.sidecar_enabled) unreachable;
            assert(connection_index < App.sidecar_count);
            const server: *Server = @ptrCast(@alignCast(ctx));
            log.info(
                "sidecar: connection {d} disconnected (reason={s})",
                .{ connection_index, @tagName(reason) },
            );

            server.sidecar_connections_ready[connection_index] = false;

            if (App.sidecar_enabled) {
                for (&server.shm_dispatch.entries) |*entry| {
                    switch (entry.stage) {
                        .free => continue,

                        // Writes committed, HTML available — deliver normally.
                        .render_complete => server.encode_shm_response(entry),

                        // Writes committed, no HTML — fallback 200.
                        .write_complete => server.shm_fallback_response(entry),

                        // Not committed — 503 and cancel.
                        .combined_pending,
                        .combined_complete,
                        .route_prefetch_pending,
                        .route_prefetch_complete,
                        .write_pending,
                        => {
                            if (entry.connection) |conn_ptr| {
                                const conn: *Connection = @ptrCast(@alignCast(conn_ptr));
                                const resp = sidecar_unavailable_response(conn);
                                conn.keep_alive = false;
                                conn.set_response(resp.offset, resp.len);
                            }
                            server.shm_dispatch.cancel_entry(entry);
                        },
                    }
                }
            }

            // Reset handler state.
            for (&server.handlers) |*handler| {
                if (handler.connection_index != connection_index) continue;
                handler.on_sidecar_close();
                handler.reset_handler_state();
            }
        }

        /// Writes committed but sidecar died before render. Send fallback
        /// HTML with the committed status. Never retry — retrying would
        /// re-execute writes (duplicate mutations).
        fn shm_fallback_response(server: *Server, entry: *ShmDispatch.Entry) void {
            // Only entries that finished writing but lost their render
            // should land here — fallback for an earlier stage would
            // indicate a missed cleanup elsewhere.
            assert(entry.stage == .write_complete);
            const conn: *Connection = @ptrCast(@alignCast(entry.connection orelse {
                server.shm_dispatch.release_entry(entry);
                return;
            }));
            if (conn.state != .ready) {
                server.shm_dispatch.release_entry(entry);
                return;
            }

            const sm = server.state_machine;
            const fallback_html =
                "<html><body>Operation completed. Refresh for full page.</body></html>";
            const commit_result = App.encode_response(
                entry.handle_status,
                fallback_html,
                &conn.send_buf,
                conn.is_datastar_request,
                entry.handle_session_action,
                entry.msg.user_id,
                false,
                false,
                sm.secret_key,
            );

            conn.keep_alive = commit_result.response.keep_alive;
            conn.set_response(commit_result.response.offset, commit_result.response.len);
            server.shm_dispatch.release_entry(entry);
        }

        /// Terminate a specific sidecar bus connection. on_close will
        /// fire, clearing sidecar_connections_ready and recovering
        /// the slot. main.zig detects the disconnect and tells the
        /// supervisor to restart.
        fn terminate_sidecar_connection(server: *Server, connection_idx: u8) void {
            if (!App.sidecar_enabled) unreachable;
            assert(connection_idx < App.sidecar_count);
            server.sidecar_bus.terminate_connection(connection_idx);
        }

        /// Sidecar response timeout — terminate the connection if the SHM
        /// dispatch has been pending for too long. A stuck handler (infinite
        /// loop, deadlocked await, long GC) blocks the pipeline.
        /// Uses existing recovery: kill → on_close → 503 or render fallback.
        fn timeout_sidecar_response(server: *Server) void {
            if (!App.sidecar_enabled) return;
            if (!server.sidecar_any_ready()) return;
            comptime assert(sidecar_response_timeout_ticks > 0);

            for (&server.shm_dispatch.entries) |*entry| {
                // Only timeout entries waiting for sidecar response.
                const pending = (entry.stage == .combined_pending or
                    entry.stage == .route_prefetch_pending);
                if (!pending) continue;

                const elapsed = server.tick_count -% entry.pending_since;
                if (elapsed >= sidecar_response_timeout_ticks) {
                    const fmt = "sidecar: response timeout " ++
                        "({d} ticks, stage={s}, op={s}), terminating";
                    log.warn(fmt, .{
                        elapsed,
                        @tagName(entry.stage),
                        @tagName(entry.operation),
                    });
                    // Terminate the sidecar bus connection (triggers sidecar_on_close → 503).
                    server.terminate_sidecar_connection(0);
                    return;
                }
            }
        }

        // =============================================================
        // Worker dispatch — tick-loop operations
        // =============================================================

        /// Parse dispatch entries from a SHM RESULT and add to pending index.
        /// `wal_op` is the op of the WAL entry that recorded these dispatches
        /// (captured at append time, not derived from wal.op).
        fn add_dispatches_to_pending(
            server: *Server,
            entry: *const ShmDispatch.Entry,
            wal_op: u64,
        ) void {
            assert(wal_op > 0);
            assert(entry.handle_dispatch_count > 0);
            const pd = @import("pending_dispatch.zig");
            var dpos: usize = 0;
            for (0..entry.handle_dispatch_count) |_| {
                const parsed = pd.parse_one_dispatch(entry.handle_dispatches, &dpos) orelse break;
                // The worker name IS the operation name in the new model.
                // Look up the operation enum value from the worker name.
                const Operation = @import("../message.zig").Operation;
                const worker_op = Operation.from_string(parsed.name) orelse {
                    log.warn("unknown worker operation '{s}', dropping dispatch", .{parsed.name});
                    continue;
                };
                var dispatch = pd.PendingDispatch{
                    .op = wal_op,
                    .operation = @intFromEnum(worker_op),
                    .name = undefined,
                    .name_len = @intCast(parsed.name.len),
                    .args = undefined,
                    .args_len = @intCast(parsed.args.len),
                    .dispatched_at = server.state_machine.now,
                    .state = .pending,
                };
                stdx.copy_disjoint(.exact, u8, dispatch.name[0..parsed.name.len], parsed.name);
                stdx.copy_disjoint(.exact, u8, dispatch.args[0..parsed.args.len], parsed.args);
                if (!server.pending_index.add(dispatch)) {
                    log.warn(
                        "pending index full or duplicate, dropping dispatch op={d}",
                        .{wal_op},
                    );
                    break;
                }
            }
        }

        /// Scan pending index for unresolved dispatches and send CALLs.
        /// Stops when no more pending entries or all SHM slots are full (backpressure).
        fn dispatch_pending_workers(server: *Server) void {
            const idx = &server.pending_index;
            assert(idx.len <= idx.entries.len);
            for (idx.entries[0..idx.len]) |*pd_entry| {
                if (pd_entry.state != .pending) continue;
                assert(pd_entry.op > 0); // 0 is the root entry — never pending

                const slot = server.worker_dispatch.acquire_slot() orelse return; // backpressure
                if (!server.worker_dispatch.dispatch(
                    slot,
                    pd_entry.name[0..pd_entry.name_len],
                    pd_entry.args[0..pd_entry.args_len],
                    pd_entry.op,
                    server.tick_count,
                )) {
                    log.warn("worker dispatch failed (frame too large) for op={d}", .{pd_entry.op});
                    continue; // skip this dispatch, try others
                }
                pd_entry.state = .in_flight;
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
            if (!App.sidecar_enabled) return;

            while (server.worker_dispatch.take_completed()) |w_entry| {
                const dispatch_op = w_entry.dispatch_op;
                assert(dispatch_op > 0); // WAL ops are 1-based; 0 means uninitialized
                const is_failure = w_entry.result_flag != .success;

                // Look up the completion operation from the pending index.
                const pd_entry = server.pending_index.find_by_op(dispatch_op);
                if (pd_entry == null) {
                    server.worker_dispatch.release(w_entry);
                    continue;
                }
                const msg_mod = @import("../message.zig");
                const completion_op: msg_mod.Operation = @enumFromInt(pd_entry.?.operation);

                log.debug("worker completed: op={d} flag={s} → routing .{s}", .{
                    dispatch_op,
                    if (is_failure) @as([]const u8, "failure") else "success",
                    @tagName(completion_op),
                });

                // Acquire a sidecar pipeline slot.
                const shm_entry = server.shm_dispatch.acquire_entry() orelse {
                    log.warn(
                        "worker completion: no free sidecar slot for .{s}, retry next tick",
                        .{@tagName(completion_op)},
                    );
                    return; // Leave in completed state, retry next tick.
                };

                // Tag the ShmDispatch entry so execute_shm_writes records a
                // WAL completion entry (not a normal mutation) and resolves
                // the pending index.
                shm_entry.worker_completes_op = dispatch_op;

                // Build a synthetic message with the worker result as body.
                var msg = std.mem.zeroes(msg_mod.Message);
                msg.operation = completion_op;
                const result_len = @min(w_entry.result_len, msg_mod.body_max);
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    msg.body[0..result_len],
                    w_entry.result_data[0..result_len],
                );

                // Release the worker dispatch slot (data copied to shm_entry).
                server.worker_dispatch.release(w_entry);

                _ = server.shm_dispatch.start_combined_request(
                    shm_entry,
                    completion_op,
                    msg,
                    msg.body[0..result_len],
                    "",
                    0,
                    null, // no HTTP connection — response discarded
                    server.tick_count,
                );
            }
        }

        /// Check for in-flight workers past their deadline. Resolve as dead.
        fn check_worker_deadlines(server: *Server) void {
            const deadline = @import("constants.zig").worker_deadline_ticks;
            comptime assert(deadline > 0);
            while (server.worker_dispatch.check_deadlines(server.tick_count, deadline)) |entry| {
                const dispatch_op = entry.dispatch_op;
                assert(dispatch_op > 0);

                // WAL: record dead-dispatch entry.
                if (server.wal) |wal| {
                    if (!wal.disabled) {
                        if (server.pending_index.find_by_op(dispatch_op)) |pd_entry| {
                            const sm = server.state_machine;
                            wal.append_dead_dispatch(
                                @enumFromInt(pd_entry.operation),
                                sm.now,
                                dispatch_op,
                                &server.wal_scratch,
                            );
                        }
                    }
                }

                server.pending_index.resolve(dispatch_op, .dead);
                server.worker_dispatch.release(entry);
                log.warn("worker deadline: op={d}", .{dispatch_op});
            }
        }

        fn log_metrics(server: *Server) void {
            comptime assert(metrics_interval_ticks > 0);
            if (server.tick_count % metrics_interval_ticks != 0) return;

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

        /// 503-equivalent: sidecar not connected. Distinct from
        /// unmapped (404-like). Connection: close — client should retry.
        fn sidecar_unavailable_response(conn: *Connection) struct { offset: u32, len: u32 } {
            const body = "service unavailable\n";
            const response = "HTTP/1.1 503 Service Unavailable\r\n" ++
                "Content-Type: text/plain\r\n" ++
                "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n" ++
                "Connection: close\r\n" ++
                "\r\n" ++
                body;
            assert(response.len <= conn.send_buf.len);
            stdx.copy_disjoint(.exact, u8, conn.send_buf[0..response.len], response);
            return .{ .offset = 0, .len = response.len };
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
            var active_slots: u32 = 0;
            for (&server.pipeline_slots) |*slot| {
                if (slot.stage != .idle) {
                    active_slots += 1;
                    // Per A/A/A audit Q-C: worker-completion slots are
                    // framework-internal; no HTTP connection ever
                    // existed. They are marked by a non-zero
                    // worker_completes_op on the sidecar SlotState.
                    if (App.sidecar_enabled and
                        slot.sidecar.worker_completes_op != 0)
                    {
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

            // handle_lock must be null after tick — .handle is synchronous,
            // acquired and released within the same tick. If the lock is
            // held after tick, a slot entered .handle but didn't complete.
            assert(server.handle_lock == null);

            // Handler invariants — per-slot structural checks.
            // Each handler checked independently — no shared state.
            for (&server.handlers) |*handler| {
                handler.invariants();
            }
        }
    };
}
