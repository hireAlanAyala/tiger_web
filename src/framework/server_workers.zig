//! The server's workers and crons: a worker dispatched by a handle of
//! either runtime, from the checks that the server can take and record
//! it, through its CALL and its completion, to its end, dead or done;
//! and the crons' runs. Its own file because `server.zig` is near the
//! blob limit. Functions that take the server (`Server.Workers`), called
//! by its tick, its poll and its commit paths.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cron = @import("cron.zig");
const fw_worker = @import("worker.zig");
const marks = @import("marks.zig");
const server_file = @import("server.zig");
const protocol = @import("protocol.zig");
const WorkerOutcome = protocol.WorkerOutcome;
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

const CancelOutcome = server_file.CancelOutcome;
const SidecarChannel = server_file.SidecarChannel;

pub fn ServerWorkersType(comptime App: type, comptime Server: type) type {
    return struct {
        const PipelineSlot = Server.PipelineSlot;
        const WorkerDispatch = @FieldType(Server, "worker_dispatch");
        const HandleRender = @import("sidecar_dispatch.zig").HandleRenderType(App.body_max);

        /// Null when what a native handle dispatched can be committed;
        /// otherwise what its client is told, with a warning. The calls
        /// were within the limits, the operation is one that writes
        /// (else the request failed: the handler has to change), the
        /// server has a working log to record them in (else nothing was
        /// applied, and asking again will not help until the server is
        /// restarted: `dispatches_have_log`), and the pending index has
        /// room (else nothing was applied, and asking again can work).
        /// Pair: a sidecar's handle is held to the same four, with the
        /// same answers: the first where its `worker` call throws, the
        /// others when its RESULT is parsed (`dispatches_have_log`,
        /// `dispatches_have_room`).
        pub fn native_dispatches_refused(
            server: *const Server,
            reference: u128,
            operation: App.Operation,
            dispatches: *const fw_worker.DispatchScope,
        ) ?CancelOutcome {
            assert(dispatches.count <= constants.dispatches_per_handle_max);
            if (dispatches.refused) |refusal| {
                assert(dispatches.refused_name.len > 0);
                switch (refusal) {
                    .too_many => log.mark.warn("ref={x:0>32}: handle refused: .{s}: " ++
                        "worker.{s}: a handle dispatches at most {d} workers", .{
                        reference,
                        @tagName(operation),
                        dispatches.refused_name,
                        constants.dispatches_per_handle_max,
                    }),
                    .body_too_large => log.mark.warn("ref={x:0>32}: handle refused: .{s}: " ++
                        "worker.{s}: the body is more than {d} bytes of JSON", .{
                        reference,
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
                log.mark.warn("ref={x:0>32}: handle refused: .{s} dispatches {d} workers " ++
                    "and is not marked as a mutation", .{
                    reference,
                    @tagName(operation),
                    dispatches.count,
                });
                return .failed;
            }
            if (!dispatches_have_log(server, reference, operation, dispatches.count)) {
                return .no_log;
            }
            if (pending_has_room(server, dispatches.count, 0)) return null;
            log.mark.warn("ref={x:0>32}: handle refused: no room: .{s} dispatches {d} " ++
                "workers and {d} are waiting already. The limit is {d}", .{
                reference,
                @tagName(operation),
                dispatches.count,
                server.pending_index.len,
                server.pending_index.entries.len,
            });
            return .no_room;
        }

        /// Whether the pending index can take every dispatch this
        /// slot's handler returned (with a warning when it cannot). A
        /// dispatch is logged with the request's writes, so one the
        /// index has no place for must be refused here: logged and then
        /// dropped, it would be lost until the next start and come back
        /// then. Nothing adds to the index between this check and the
        /// commit: adding is a mutation's, and this slot has the turn.
        pub fn dispatches_have_room(server: *const Server, slot: *const PipelineSlot) bool {
            assert(slot.stage == .handle_pending);
            const count = slot.sidecar.handle_dispatch_count;
            assert(count <= constants.dispatches_per_handle_max);
            if (count == 0) return true;
            assert(slot.sidecar.is_mutation);
            // A completion frees the place of the dispatch it ends
            // before its own are added, as recovery does.
            const completes: u8 = @intFromBool(slot.sidecar.worker_completes_op != 0);
            if (pending_has_room(server, count, completes)) return true;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} dispatches " ++
                "{d} workers and {d} are waiting already. The limit is {d}", .{
                slot.reference,
                @tagName(slot.sidecar.operation),
                count,
                server.pending_index.len - completes,
                server.pending_index.entries.len,
            });
            return false;
        }

        /// Whether the server can record the `count` workers a handle
        /// of either runtime dispatched (with a warning when it
        /// cannot). What it protects: a dispatch is recorded only in
        /// the log entry of its handle (`wal.zig`), and the client is
        /// told the request succeeded. With no log (a server started
        /// without one: test servers), or one turned off after a write
        /// to it failed (`Wal.disabled`, kept running by the owner's
        /// decision: `decision-wal-dispatch-crash.md`), the dispatch
        /// would be queued in memory only, and lost with no record if
        /// the server stopped before its completion committed. What it
        /// gets instead: the operation is refused whole, before any of
        /// it is applied: a request's client is told nothing changed
        /// and that asking again will not help (`.no_log`): it will
        /// not, until the server is restarted with a log it can write.
        /// Who checks: `parse_combined_result_into_slot` for a
        /// sidecar's answer (a request's, a worker completion's, a
        /// cron's), `native_dispatches_refused` for a Zig handle's.
        /// A handle that dispatches nothing is not held to it: its
        /// writes are in the database, which is the record of them.
        ///
        /// Not covered: the one entry whose write fails. It was
        /// checked with the log working, its transaction commits, and
        /// its dispatches run unrecorded (`log_off_dispatches`).
        pub fn dispatches_have_log(
            server: *const Server,
            reference: u128,
            operation: App.Operation,
            count: u8,
        ) bool {
            assert(reference != 0);
            assert(count <= constants.dispatches_per_handle_max);
            if (count == 0) return true;
            assert(operation.is_mutation());
            if (server.wal) |wal| {
                if (!wal.disabled) return true;
            }
            log.mark.warn("ref={x:0>32}: handle refused: no log: .{s} dispatches {d} " ++
                "workers, and the server {s}: the dispatch would not be recorded. " ++
                "Nothing applied", .{
                reference,
                @tagName(operation),
                count,
                if (server.wal == null)
                    "has no log"
                else
                    "has turned its log off after a write to it failed (restart it)",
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

            const frame_len = sd.build_worker_completion_frame(slot_buf, request_id, &.{
                .now_ms = slot.now_ms,
                .seed = slot.random.seed,
                .operation = @intFromEnum(msg.operation),
                .id = msg.id,
                .outcome = outcome,
                .body = body,
            });
            bus.finalize_slot_send(slot_idx, @intCast(frame_len), slot.channel.?.process);

            slot.msg = msg;
            slot.sidecar.request_id = request_id;
            Server.Failures.call_sent(slot, .handle_pending);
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

        /// Add the dispatches of the entry just committed (`wal_op`) to
        /// the pending index. For a handle of either runtime:
        /// `dispatches` is the section the entry holds.
        /// `dispatched_at` is the dispatching operation's time, in
        /// seconds: what its log entry is stamped with, and what
        /// recovery gives the dispatch when it reads the entry back.
        pub fn add_dispatches_to_pending(
            server: *Server,
            dispatches: []const u8,
            count: u8,
            wal_op: u64,
            dispatched_at: i64,
        ) void {
            assert(wal_op > 0);
            assert(dispatched_at > 0);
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
                    dispatched_at,
                ).?;
                // There is room (`pending_has_room`), and no other
                // dispatch has this identity: every entry has a place
                // of its own in the log, also one the log could not
                // write (`Wal.disabled`).
                const added = server.pending_index.add(dispatch);
                assert(added);
            }
            assert(dpos == dispatches.len);
            const wal = server.wal.?;
            if (wal.disabled) {
                // Pair: a handle that dispatches while the log is off is
                // refused (`dispatches_have_log`), so these are the
                // entry whose own write turned it off.
                assert(wal_op == wal.op_unwritten_first);
                server.log_off_dispatches += count;
            }
        }

        /// A dispatch ended (completed or dead) while the log takes no
        /// writes. If the dispatch itself is in the log, the log now
        /// says it is unfinished, and a restart runs its worker again:
        /// counted, to be reported (`log_off_report`).
        pub fn log_off_count_completion(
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
        pub fn log_off_report(server: *const Server) void {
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

        /// The sidecar process `process` is gone or, when the server
        /// gave up on it (`terminate_sidecar_connection`), is killed
        /// before any worker is sent again (when the kernel named its
        /// pid; when not, it may still run). Each worker that was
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
        pub fn workers_of_ended_process(server: *Server, process: u64) void {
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

                Server.Failures.worker_run_failed(server, .{
                    .reference = entry.reference,
                    .operation = @enumFromInt(pending.operation),
                    .dispatch_op = dispatch_id.op,
                    .dispatch_index = dispatch_id.index,
                    .attempt = pending.runs,
                    // Cut off now, as the server learns its process ended.
                    .call_ticks = server.tick_count -% entry.dispatched_tick,
                }, .worker_process_ended, "");
                if (pending.runs < constants.worker_runs_max) {
                    log.mark.warn("ref={x:0>32}: worker op={d} index={d}: its sidecar process " ++
                        "ended while it ran (run {d} of {d}). It is run again", .{
                        entry.reference,
                        dispatch_id.op,
                        dispatch_id.index,
                        pending.runs,
                        constants.worker_runs_max,
                    });
                    server.worker_dispatch.run_again(entry);
                    pending.state = .pending;
                } else {
                    log.mark.warn("ref={x:0>32}: worker op={d} index={d}: its sidecar process " ++
                        "ended while it ran, {d} times. It is not run again: its completion " ++
                        "handler is told", .{
                        entry.reference,
                        dispatch_id.op,
                        dispatch_id.index,
                        pending.runs,
                    });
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

        /// Scan pending index for unresolved dispatches and send CALLs.
        /// Stops when no more pending entries or all SHM slots are full (backpressure).
        /// Each CALL is for one sidecar process; with none ready the
        /// dispatches wait, pending, for one.
        pub fn dispatch_pending_workers(server: *Server) void {
            // Reachability: gated by `sidecar_bus_wired` in tick.
            assert(server.sidecar_bus_wired);
            // A process given up on may still be running a worker that
            // `workers_of_ended_process` has marked to run again: none
            // is sent until that process has been killed (every kill
            // taken, `sidecar_kill_take`). The owner takes them after
            // each call into the server, so this waits for a moment.
            for (server.sidecar_kills) |kill| if (kill != null) return;
            const idx = &server.pending_index;
            assert(idx.len <= idx.entries.len);
            for (idx.entries[0..idx.len]) |*pd_entry| {
                if (pd_entry.state != .pending) continue;
                assert(pd_entry.id.valid());

                const channel = worker_channel(server) orelse return;
                const slot = server.worker_dispatch.acquire_slot() orelse return; // backpressure
                assert(pd_entry.runs < constants.worker_runs_max);
                // Each run gets the worker's whole timeout.
                const operation: App.Operation = @enumFromInt(pd_entry.operation);
                server.worker_dispatch.dispatch(
                    slot,
                    pd_entry.name[0..pd_entry.name_len],
                    pd_entry.args[0..pd_entry.args_len],
                    pd_entry.id,
                    channel.process,
                    server.tick_count,
                    App.worker_timeout_ticks(operation),
                );
                pd_entry.state = .in_flight;
                pd_entry.runs += 1;
                // The run's own reference: a run is not a slot's.
                const entry = &server.worker_dispatch.entries[slot];
                assert(entry.reference == 0);
                entry.reference = Server.Failures.reference_take(server);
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
        pub fn process_worker_completions(server: *Server) void {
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
                if (outcome == .no_answer) assert(result.len == 0);
                if (outcome == .failed and w_entry.deliveries == 0) {
                    worker_failed_report(server, w_entry, pd_entry.runs, completion_op, result);
                }
                const body = if (outcome == .returned) result else "";
                server.worker_dispatch.deliver(w_entry);

                // Worker completion: no HTTP connection. Tag the slot
                // so commit_execute_writes records a WAL completion
                // entry (not a normal mutation) and resolves the
                // pending index.
                slot.kind = .worker_completion;
                slot.connection = null;
                slot.channel = channel;
                slot.pending_since = server.tick_count;
                // A new operation, with its own time: not its dispatch's.
                assert(slot.now_ms == 0);
                slot.now_ms = server.state_machine.now_ms;
                Server.Failures.slot_reference_take(server, slot);
                slot.sidecar.worker_completes_op = dispatch_id.op;
                slot.sidecar.worker_completes_index = dispatch_id.index;
                slot.sidecar.worker_entry = server.worker_dispatch.entry_index(w_entry);
                slot.sidecar.worker_delivery = w_entry.deliveries;

                if (!send_worker_completion_for_slot(server, slot, msg, outcome, body)) {
                    log.warn(
                        "ref={x:0>32}: worker completion: send failed for op={d}, slot reset",
                        .{ slot.reference, dispatch_id.op },
                    );
                    server.pipeline_reset(slot);
                }
            }
        }

        /// A worker's run that failed, said once (on its outcome's first
        /// delivery) and recorded once: one line and one record per run.
        fn worker_failed_report(
            server: *Server,
            entry: *const WorkerDispatch.Entry,
            runs: u8,
            operation: App.Operation,
            result: []const u8,
        ) void {
            assert(entry.outcome == .failed);
            assert(entry.deliveries == 0);
            const cause: @import("failure_record.zig").Cause = switch (entry.run_failure) {
                .threw => .worker_failed,
                .result_too_large => .worker_result_too_large,
                .queries_too_many => .worker_queries_too_many,
                .none => unreachable,
            };
            log.mark.warn("ref={x:0>32}: worker failed: .{s} (dispatch op={d} index={d}, " ++
                "{s}): {s}", .{
                entry.reference,
                @tagName(operation),
                entry.dispatch_op,
                entry.dispatch_index,
                @tagName(cause),
                result,
            });
            const text = if (cause == .worker_failed)
                result[0..@min(result.len, protocol.failure_text_max)]
            else
                "";
            Server.Failures.worker_run_failed(server, .{
                .reference = entry.reference,
                .operation = operation,
                .dispatch_op = entry.dispatch_op,
                .dispatch_index = entry.dispatch_index,
                .attempt = runs,
                // To its answer, not to now: the completion it is
                // reported with may have waited for a slot.
                .call_ticks = entry.answered_tick -% entry.dispatched_tick,
            }, cause, text);
        }

        /// Start the cron that is due, if one is and it can run now:
        /// a sidecar is ready, no cron runs (one at a time, server
        /// wide), an idle slot is free and, for a cron that writes, the
        /// mutation turn is free. Otherwise it stays due, and nothing
        /// is taken. Tried where a worker's completion is, after it
        /// (`poll_sidecar`, `resume_mutation_waiter`), and before the
        /// requests that wait for the turn: a cron that writes would
        /// otherwise wait for as long as requests keep coming.
        pub fn cron_try_start(server: *Server) void {
            assert(server.sidecar_bus_wired);
            assert(!server.commit_dispatch_entered);
            if (comptime App.crons.len == 0) return;
            const index = server.cron_schedule.next(server.tick_count) orelse return;
            const operation = App.crons[index];
            if (operation.is_mutation() and server.mutation_turn != null) return;
            const slot = server.acquire_idle_slot() orelse return;
            const channel = server.ready_channel() orelse return;
            assert(slot.stage == .idle);
            assert(slot.kind == .none);
            assert(slot.channel == null);

            server.cron_schedule.start(index, server.tick_count);
            slot.kind = .cron;
            slot.cron_index = index;
            slot.channel = channel;
            slot.pending_since = server.tick_count;
            assert(slot.now_ms == 0);
            slot.now_ms = server.state_machine.now_ms;
            Server.Failures.slot_reference_take(server, slot);
            cron_run_send(server, slot, operation);
        }

        /// Run a cron's prefetch, as its spec says (every parameter is
        /// the time or a number: `project.cron_intervals_check`), and
        /// send the handle_render CALL a request whose route has run
        /// would have: no route, no body, an id of zeros, the rows. A
        /// query that fails, or a CALL that cannot be sent, fails the
        /// run, and its slot is let go.
        fn cron_run_send(server: *Server, slot: *PipelineSlot, operation: App.Operation) void {
            assert(slot.kind == .cron);
            assert(slot.stage == .idle);
            const spec = &App.prefetch_specs[@intFromEnum(operation)].?;
            var msg = std.mem.zeroes(App.Message);
            msg.operation = operation;

            const sd = @import("sidecar_dispatch.zig");
            var rows_buf: [HandleRender.rows_max]u8 = undefined;
            var params_buf: [sd.handle_render_params_max]u8 = undefined;
            const no_path_params: @import("parse.zig").RouteParams = .{};
            const prefetched = Server.execute_prefetch_queries(
                server.state_machine.storage,
                spec,
                &msg,
                &Server.operation_context(slot),
                &no_path_params,
                "",
                &rows_buf,
                &params_buf,
                slot.reference,
            );
            const sent = if (prefetched) |rows| server.send_combined_for_slot(
                slot,
                msg,
                null,
                rows_buf[0..rows.rows_len],
                rows.row_set_count,
            ) else false;
            if (!sent) {
                Server.Failures.cron_unsent(
                    server,
                    slot,
                    operation,
                    if (prefetched == null) .query_failed else .send_failed,
                );
                // Its query's failure is logged where it ran; a CALL
                // not sent (the shared memory is not set up) is a
                // failure as well, and it waits as one does. Its slot
                // is not cancelled: counted here (`failure_count`).
                server.tracer.count(.{ .cron_runs_by_failure = .{ .outcome = .failed } }, 1);
                cron_run_end(server, slot, .failed);
                server.pipeline_reset(slot);
            }
        }

        /// Tell the schedule a cron's run has ended, and log it: a run
        /// that ended is debug, with its handler's status (which goes
        /// nowhere else) and how long it took; a failure and a refusal
        /// for room are warnings, with when it runs next. Why a run
        /// failed is logged where it failed. Called before the slot is
        /// let go (`pipeline_reset` asserts it).
        pub fn cron_run_end(
            server: *Server,
            slot: *const PipelineSlot,
            outcome: cron.Outcome,
        ) void {
            // A project with no crons has no cron slot.
            if (comptime App.crons.len == 0) unreachable;
            assert(slot.kind == .cron);
            assert(slot.stage != .idle or outcome == .failed);
            const index = slot.cron_index.?;
            assert(server.cron_schedule.running.? == index);
            const name = @tagName(App.crons[index]);
            const finished = server.cron_schedule.finish(index, server.tick_count, outcome);
            assert(server.cron_schedule.running == null);
            const wait_ms = @as(u64, finished.wait_ticks) * constants.tick_ms;
            switch (outcome) {
                .applied => log.debug("cron .{s}: {s}, {d} ticks", .{
                    name,
                    @tagName(slot.sidecar.handle_status),
                    finished.duration_ticks,
                }),
                .failed => log.mark.warn("ref={x:0>32}: cron .{s}: failed, {d} in a row; it " ++
                    "runs again in {d} ms", .{ slot.reference, name, finished.failures, wait_ms }),
                .no_room => log.mark.warn("ref={x:0>32}: cron .{s}: its answer was refused " ++
                    "for what the server lacks now (a place for its workers or a buffer, or " ++
                    "a log to record its workers in), nothing applied; it runs again in {d} " ++
                    "ms", .{
                    slot.reference,
                    name,
                    wait_ms,
                }),
            }
        }

        /// A worker that has not answered within its timeout will not
        /// be waited for: its completion handler runs, told the outcome
        /// is `no_answer`, as it would for a worker that answered. The
        /// dispatch is resolved when that handler commits.
        pub fn check_worker_deadlines(server: *Server) void {
            assert(server.sidecar_bus_wired);
            while (server.worker_dispatch.expire_past_deadline(server.tick_count)) |entry| {
                assert(entry.state == .completed);
                assert(entry.outcome == .no_answer);
                // Pair: a worker is sent from its pending entry, which
                // stays until its completion commits.
                const pending = server.pending_index.find(entry.dispatch_id()).?;
                const operation: App.Operation = @enumFromInt(pending.operation);
                assert(entry.timeout_ticks == App.worker_timeout_ticks(operation));
                Server.Failures.worker_run_failed(server, .{
                    .reference = entry.reference,
                    .operation = operation,
                    .dispatch_op = entry.dispatch_op,
                    .dispatch_index = entry.dispatch_index,
                    .attempt = pending.runs,
                    .call_ticks = server.tick_count -% entry.dispatched_tick,
                }, .worker_deadline, "");
                log.mark.warn("ref={x:0>32}: worker missed its deadline: .{s} ran past its " ++
                    "timeout of {d} s (dispatch op={d} index={d}). Its completion handler " ++
                    "is told", .{
                    entry.reference,
                    @tagName(operation),
                    entry.timeout_ticks * constants.tick_ms / std.time.ms_per_s,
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
        pub fn worker_completion_abandoned(
            server: *Server,
            entry: *WorkerDispatch.Entry,
            reference: u128,
        ) void {
            assert(entry.state == .delivering);
            assert(entry.dispatch_op > 0);
            assert(reference != 0);
            if (entry.deliveries < constants.worker_completion_deliveries_max) {
                log.mark.warn("ref={x:0>32}: worker completion: op={d} did not commit, " ++
                    "delivery {d} of {d}. Delivering the result again", .{
                    reference,
                    entry.dispatch_op,
                    entry.deliveries,
                    constants.worker_completion_deliveries_max,
                });
                server.worker_dispatch.redeliver(entry);
            } else {
                worker_resolve_dead(
                    server,
                    entry,
                    reference,
                    "its completion handler never committed",
                );
            }
        }

        /// The end of a dispatch that will not complete: recorded in the
        /// log, so that a restart does not run the worker again, and
        /// forgotten.
        /// `reference` is the operation's that ended it: a completion's
        /// slot, which can be zero only where the dispatch ends with no
        /// operation of its own (stop 2: the worker's run).
        pub fn worker_resolve_dead(
            server: *Server,
            entry: *WorkerDispatch.Entry,
            reference: u128,
            comptime reason: []const u8,
        ) void {
            assert(entry.state != .free);
            const dispatch_id = entry.dispatch_id();
            assert(dispatch_id.valid());

            var completion: ?App.Operation = null;
            if (server.pending_index.find(dispatch_id)) |pd_entry| {
                completion = @enumFromInt(pd_entry.operation);
                if (server.wal) |wal| {
                    // Not an operation's: the server's own record, at
                    // the server's time.
                    wal.append_dead_dispatch(
                        completion.?,
                        @divFloor(server.state_machine.now_ms, std.time.ms_per_s),
                        dispatch_id,
                        &server.wal_scratch,
                    );
                    log_off_count_completion(server, dispatch_id);
                }
            }

            server.pending_index.resolve(dispatch_id, .dead);
            server.worker_dispatch.release(entry);
            // The reason is in the format, where a mark can find it.
            log.mark.warn("ref={x:0>32}: worker dispatch dead: .{s} op={d} index={d}: " ++
                reason, .{
                reference,
                if (completion) |operation| @tagName(operation) else "(not pending)",
                dispatch_id.op,
                dispatch_id.index,
            });
        }
    };
}
