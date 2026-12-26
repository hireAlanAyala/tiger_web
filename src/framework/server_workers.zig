//! The server's workers and crons: a worker dispatched by a handle of
//! either runtime, from the checks that the server can take and record
//! it, through its run in a worker process of its own and the end of
//! that run, to the operation submitted for it and the entry that
//! resolves it; and the crons' runs. Its own file because `server.zig`
//! is near the blob limit. Functions that take the server
//! (`Server.Workers`), called by its tick, its poll and its commit
//! paths.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cron = @import("cron.zig");
const failure_record = @import("failure_record.zig");
const fw_worker = @import("worker.zig");
const marks = @import("marks.zig");
const pd = @import("pending_dispatch.zig");
const server_file = @import("server.zig");
const protocol = @import("protocol.zig");
const wal_file = @import("wal.zig");
const json_check = @import("json_check.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

const CancelOutcome = server_file.CancelOutcome;
const SidecarChannel = server_file.SidecarChannel;

pub fn ServerWorkersType(comptime App: type, comptime Server: type) type {
    return struct {
        const PipelineSlot = Server.PipelineSlot;
        const WorkerDispatch = @FieldType(Server, "worker_dispatch");
        const HandleRender = @import("sidecar_dispatch.zig").HandleRenderType(App.body_max);
        const SidecarAnswer = @import("sidecar_answer.zig").SidecarAnswerType(App);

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
            // A Zig handle resolves no dispatch: a submitted operation
            // is a sidecar's (`submitted_send`).
            if (pending_has_room(server, dispatches.count)) return null;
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
        ///
        /// An operation submitted for a dispatch is never refused: it
        /// resolves that dispatch in the transaction that records its
        /// own, at most one (`submitted_dispatches_max`, a violation
        /// when its answer was parsed), so its own takes the place the
        /// resolved one gives up, in the order the commit and recovery
        /// apply the entry. The liveness of the workers rests on it:
        /// were it refused, its dispatch would wait for a place only
        /// another dispatch's end can free, and every unresolved
        /// dispatch could come to wait so, none ever resolving.
        pub fn dispatches_have_room(server: *const Server, slot: *const PipelineSlot) bool {
            assert(slot.stage == .handle_pending);
            const count = slot.sidecar.handle_dispatch_count;
            assert(count <= constants.dispatches_per_handle_max);
            if (count == 0) return true;
            assert(slot.sidecar.is_mutation);
            if (slot.sidecar.worker_completes_op != 0) {
                submitted_room_check(server, slot, count);
                return true;
            }
            if (pending_has_room(server, count)) return true;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} dispatches " ++
                "{d} workers and {d} are waiting already. The limit is {d}", .{
                slot.reference,
                @tagName(slot.sidecar.operation),
                count,
                server.pending_index.len,
                server.pending_index.entries.len,
            });
            return false;
        }

        /// The room of a submitted operation's dispatches: the place of
        /// the dispatch it resolves, which the index holds, ended and
        /// served by this slot alone (I4). The index does not grow.
        fn submitted_room_check(server: *const Server, slot: *const PipelineSlot, count: u8) void {
            assert(slot.kind == .submitted);
            assert(count >= 1);
            // Pair: an answer with more was refused when it was parsed
            // (`parse_dispatches_section_into_slot`).
            assert(count <= constants.submitted_dispatches_max);
            const index = &server.pending_index;
            const resolved = index.find(.{
                .op = slot.sidecar.worker_completes_op,
                .index = slot.sidecar.worker_completes_index,
            }).?;
            assert(resolved.state == .ended);
            assert(resolved.in_slot);
            assert(!resolved.held);
            assert(index.len >= 1);
            assert(index.len - 1 + count <= index.len);
            assert(index.len <= index.entries.len);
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
        /// the server stopped before the operation submitted for it
        /// committed. What it
        /// gets instead: the operation is refused whole, before any of
        /// it is applied: a request's client is told nothing changed
        /// and that asking again will not help (`.no_log`): it will
        /// not, until the server is restarted with a log it can write.
        /// Who checks: `parse_combined_result_into_slot` for a
        /// sidecar's answer (a request's, a submitted operation's, a
        /// cron's), `native_dispatches_refused` for a Zig handle's.
        /// A handle that dispatches nothing is not held to it: its
        /// writes are in the database, which is the record of them.
        /// The one entry whose own write fails is rolled back with its
        /// transaction (`Wal.commit_prepared`, `.log_off`), so no
        /// dispatch is ever in memory only.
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

        /// Whether the pending index has room for `count` more
        /// dispatches of a handle that resolves none: a request's or a
        /// cron's, of either runtime. The one way the index grows (an
        /// operation submitted for a dispatch takes the place it
        /// resolves: `dispatches_have_room`). Held dispatches have
        /// places of their own, up to `constants.held_max`; the others,
        /// with the held past it, count against `in_flight_workers_max`,
        /// so that the index never holds more than its places. Held
        /// dispatches released (`held_release`) can take that count
        /// past `in_flight_workers_max`: such a handle is then refused
        /// until enough resolve, which nothing stops.
        fn pending_has_room(server: *const Server, count: u8) bool {
            assert(count > 0);
            assert(count <= constants.dispatches_per_handle_max);
            const index = &server.pending_index;
            comptime assert(index.entries.len ==
                constants.in_flight_workers_max + constants.held_max);
            const held = index.held_count();
            assert(held <= index.len);
            const counted = index.len - @min(held, constants.held_max);
            const room = counted + count <= constants.in_flight_workers_max;
            if (room) assert(index.len + count <= index.entries.len);
            return room;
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
            var dpos: usize = 0;
            for (0..count) |index| {
                // Pair: a sidecar's dispatches were parsed and their
                // names checked when the RESULT arrived
                // (`parse_dispatches_section_into_slot`); a native
                // handle's were written by `worker.zig`, whose names
                // are the worker operations.
                const parsed = pd.parse_one_dispatch(dispatches, &dpos).?;
                // A dispatch's target is a worker: the run time's half
                // of a pair whose other half is the build's
                // (`worker_uses_check`, `annotation_body_checks.zig`:
                // `worker.<name>(` in a `[handle]` is the one way to
                // dispatch). What the scanner cannot see (a module
                // outside the scanned directory, a name built at run
                // time) was refused with its request, `.failed` as a
                // case the build rules out would be
                // (`parse_dispatches_section_into_slot`), and never
                // reaches the log or this index.
                assert(pd.worker_operation(App.Operation, parsed.name) != null);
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
                // of its own in the log.
                const added = server.pending_index.add(dispatch);
                assert(added);
            }
            assert(dpos == dispatches.len);
            // Pair: an entry that dispatches and could not be written
            // was rolled back (`Wal.commit_prepared`, `.log_off`).
            assert(!server.wal.?.disabled);
            assert(wal_op < server.wal.?.op);
        }

        /// The log takes no writes (`Wal.disabled`): nothing
        /// worker-related happens until the restart. No run is started,
        /// and nothing is submitted for a run that ended
        /// (`dispatch_pending_workers`, `submitted_start`), so that
        /// nothing worker-related commits without its log entry: every
        /// unresolved dispatch waits for the next start, which records
        /// each once. The cost is delay, never a second record.
        fn log_off(server: *const Server) bool {
            const wal = server.wal orelse return false;
            return wal.disabled;
        }

        /// While the log takes no writes, say so at every metrics
        /// interval, with what it has cost so far. A server in this
        /// state looks healthy from outside; its log line is the only
        /// place it shows.
        pub fn log_off_report(server: *const Server) void {
            const wal = server.wal orelse return;
            if (!wal.disabled) return;
            log.mark.warn("running without the log since op {d}: {d} entries not written. " ++
                "Worker work waits for a restart: {d} worker dispatches unresolved, none " ++
                "run or submitted until then; a request whose handler dispatches a worker " ++
                "is refused", .{
                wal.op_unwritten_first,
                wal.entries_unwritten,
                server.pending_index.len,
            });
        }

        /// At every metrics interval, the dispatches held: work that
        /// is stopped, which no request's answer shows.
        pub fn held_report(server: *const Server) void {
            const held = server.pending_index.held_count();
            if (held == 0) return;
            log.mark.warn("{d} worker dispatches held (their failure actions were " ++
                "refused: deploy a fix, or restart the server, and they are sent again)", .{
                held,
            });
        }

        /// At start, once the log is recovered: every dispatch it left
        /// unresolved ended with the server that ran it, and is never
        /// run again (a worker runs at most once per dispatch, I2). One
        /// whose end the log holds (entry 5) keeps it, and what it came
        /// to is submitted: the operation it named, with its id and
        /// data, or its failure operation. One with no end there cannot
        /// be known to have finished or not: it ends `no_answer`, with
        /// a failure record (cause `worker_server_restarted`) and its
        /// entry 5, and its failure operation is submitted
        /// (`submitted_start`). Called once, when the sidecar is wired
        /// (`wire_sidecar`, `wire_sidecar_test`): the failure record is
        /// set by then, and nothing is dispatched before.
        pub fn recovered_end(server: *Server) void {
            assert(server.sidecar_bus_wired);
            assert(server.tick_count == 0);
            const index = &server.pending_index;
            assert(index.len <= index.entries.len);
            if (index.len == 0) return;
            // The records are stamped with the time, which the first
            // tick has not read yet.
            server.update_time();
            assert(server.state_machine.now_ms > 0);
            for (index.entries[0..index.len]) |*dispatch| {
                // Pair: recovery adds every dispatch it reads as
                // `pending`, and ends one an entry 5 names
                // (`wal.recover_dispatches`); nothing has run since.
                assert(dispatch.state != .running);
                assert(!dispatch.recovered);
                assert(!dispatch.in_slot);
                assert(!dispatch.held);
                assert(dispatch.lost == 0);
                dispatch.recovered = true;
                const worker: App.Operation = @enumFromInt(dispatch.operation);
                assert(worker.is_worker());
                if (dispatch.state == .ended) {
                    assert(dispatch.reference != 0);
                    log.mark.info("ref={x:0>32}: worker .{s} (dispatch op={d} index={d}): " ++
                        "unfinished in the log at start, its run ended ({s}): what it " ++
                        "came to is submitted", .{
                        dispatch.reference,
                        @tagName(worker),
                        dispatch.id.op,
                        dispatch.id.index,
                        @tagName(dispatch.end),
                    });
                    continue;
                }
                assert(dispatch.reference == 0);
                dispatch.end_set(.{ .failed = .{ .ended = .no_answer } }, "");
                dispatch.reference = Server.Failures.reference_take(server);
                run_ended_append(server, dispatch);
                Server.Failures.worker_run_failed(server, .{
                    .reference = dispatch.reference,
                    .operation = worker,
                    .dispatch_op = dispatch.id.op,
                    .dispatch_index = dispatch.id.index,
                    .attempt = 1,
                    // No run of this server's: nothing was timed.
                    .call_ticks = 0,
                }, .worker_server_restarted, "");
                log.mark.warn("ref={x:0>32}: worker .{s} (dispatch op={d} index={d}): " ++
                    "unfinished in the log at start. Whether it ran is not known, so it " ++
                    "is not run: its failure action .{s} is submitted", .{
                    dispatch.reference,
                    @tagName(worker),
                    dispatch.id.op,
                    dispatch.id.index,
                    @tagName(App.worker_failure(worker)),
                });
            }
        }

        /// The worker process `process` is gone: its connection closed,
        /// and its kill was asked, by the server as it ended the
        /// connection (`terminate_sidecar_connection`) or at the close,
        /// whoever made it (`sidecar_process_closed`: a worker process is
        /// paired only with a pid to kill, `sidecar_ready_refused`). Its
        /// entry is held until its reap (`WorkerDispatch.end_lost`, rule
        /// H's gone), or freed now if it had finished with its slot
        /// (`done = g`) or was reaped already: no slot is given to
        /// another run while its process may still store into it. A run
        /// that was out to it and had finished (`done = g`, the close
        /// read before the poll that would have seen it) is taken as the
        /// poll takes it: its RESULT stands whole (`lost_answer_take`),
        /// and it ends as it answered. One that had not ends `no_answer`
        /// (cause `worker_process_ended`), and is never run again: it
        /// may have done some or all of its work. A run being stopped
        /// (`stopping`) was ended by the server already: its entry is
        /// only freed. There is no entry of a run that answered, was
        /// cut short, or settled: each is taken in the poll that read it
        /// (`runs_take`), and a close comes between polls.
        pub fn workers_of_ended_process(server: *Server, process: u64) void {
            assert(server.sidecar_bus_wired);
            assert(process != 0);
            // One run per process (I7): the loop runs at most once.
            var ended: u8 = 0;
            while (server.worker_dispatch.entry_of(process)) |entry| {
                assert(ended == 0);
                ended += 1;
                assert(entry.owner == process);
                switch (entry.state) {
                    .in_flight => {
                        if (server.worker_dispatch.lost_answer_take(entry, server.tick_count)) {
                            // Its process is gone already: nothing to
                            // replace if the run failed.
                            _ = run_answered(server, entry);
                            server.worker_dispatch.release(entry);
                            continue;
                        }
                        run_end(
                            server,
                            entry.dispatch_id(),
                            .{ .failed = .{ .ended = .no_answer } },
                            "",
                            .worker_process_ended,
                            "",
                            // Cut off now, as the server learns its process ended.
                            server.tick_count -% entry.dispatched_tick,
                        );
                    },
                    .stopping => {},
                    .free, .completed, .gone => unreachable,
                }
                server.worker_dispatch.end_lost(entry);
            }
            assert(server.worker_dispatch.entry_of(process) == null);
        }

        /// A worker process to give a run to: ready, and holding no
        /// entry (`WorkerDispatch.idle`): no run is out to it, none of
        /// its answers waits, and none of its runs is being stopped. A
        /// process runs one run at a time (I7), so that stopping a run
        /// (killing its process) stops that run and nothing else.
        fn worker_channel_idle(server: *const Server) ?*const SidecarChannel {
            for (&server.sidecar_channels) |*channel| {
                if (!channel.ready) continue;
                if (channel.role != .worker) continue;
                assert(channel.process != 0);
                // Reaped, its close not yet read: it runs nothing, and a
                // run given it would wait for that close to end it.
                if (channel.reaped) continue;
                if (server.worker_dispatch.idle(channel.process)) return channel;
            }
            return null;
        }

        /// Give `pending` dispatches to idle worker processes, each in a
        /// free worker slot, in the order of the pending index. That is
        /// not the order they were dispatched in: the index fills a
        /// resolved dispatch's place with its last entry
        /// (`PendingIndex.resolve`). Each is sent within the poll that
        /// finds a process and a slot for it, so the order decides only
        /// which of several waiting goes first when processes are
        /// short. Stops when no process is idle or no slot is free: the
        /// dispatch waits, pending, and its timeout counts from when it
        /// is sent.
        ///
        /// None is sent while a kill waits to be taken
        /// (`Server.sidecar_kill_waits`). A slot whose process went
        /// before it finished with it is held until its reap
        /// (`workers_of_ended_process`), so that none of the old run
        /// reads or writes what the next is given (I7, I8). Whoever runs
        /// the server takes every kill before it calls it again
        /// (main.zig).
        pub fn dispatch_pending_workers(server: *Server) void {
            // Reachability: gated by `sidecar_bus_wired` in tick.
            assert(server.sidecar_bus_wired);
            if (server.sidecar_kill_waits()) return;
            // A run's end could not be recorded (`log_off`).
            if (log_off(server)) return;
            const index = &server.pending_index;
            assert(index.len <= index.entries.len);
            // Bounded: each pass starts one run, and the last finds no
            // dispatch pending or no process idle.
            for (0..index.entries.len + 1) |_| {
                const dispatch = pending_next(server) orelse return;
                assert(dispatch.state == .pending);
                // A worker's function is started at most once per
                // dispatch (I2): nothing sets `running` back to
                // `pending`, and a dispatch read from the log at start
                // was ended there (`recovered_end`).
                assert(!dispatch.recovered);
                assert(dispatch.reference == 0);
                assert(dispatch.id.valid());

                const channel = worker_channel_idle(server) orelse return;
                const slot = server.worker_dispatch.acquire_slot() orelse return; // backpressure
                const worker: App.Operation = @enumFromInt(dispatch.operation);
                assert(worker.is_worker());
                server.worker_dispatch.dispatch(
                    slot,
                    dispatch.name_slice(),
                    dispatch.args_slice(),
                    dispatch.id,
                    channel.process,
                    server.tick_count,
                    App.worker_timeout_ticks(worker),
                );
                dispatch.state = .running;
                // The run's own reference: a run is not a slot's. The
                // dispatch keeps it for the records of what follows.
                const entry = &server.worker_dispatch.entries[slot];
                assert(entry.reference == 0);
                entry.reference = Server.Failures.reference_take(server);
                dispatch.reference = entry.reference;
                assert(!server.worker_dispatch.idle(channel.process));
            } else unreachable;
        }

        /// The oldest dispatch whose run has not started (its id:
        /// `DispatchId.older`), or null. Not the index's order, which a
        /// resolve changes (`PendingIndex.resolve` moves the last entry
        /// into the place freed): in that order, a chain of workers,
        /// each dispatched into the place its predecessor's resolve
        /// gave up, took the front of the index again and again, and a
        /// dispatch behind it never ran while worker processes were
        /// fewer than the chains. Oldest first, as the operations of
        /// ended runs are submitted (`submitted_next`).
        fn pending_next(server: *Server) ?*pd.PendingDispatch {
            const index = &server.pending_index;
            var oldest: ?*pd.PendingDispatch = null;
            for (index.entries[0..index.len]) |*dispatch| {
                if (dispatch.state != .pending) continue;
                if (oldest) |other| {
                    if (!dispatch.id.older(other.id)) continue;
                }
                oldest = dispatch;
            }
            return oldest;
        }

        /// Take what the worker slots hold for the server since
        /// `poll_completions`: the runs that answered, the runs it cut
        /// short, and the stopped runs whose processes have finished
        /// with their slots. Called after `poll_completions`, in the same poll,
        /// so that none of these is left at a close
        /// (`WorkerDispatch.entry_of`), and the entry of a process that
        /// answered is free by the next dispatch.
        pub fn runs_take(server: *Server) void {
            assert(server.sidecar_bus_wired);
            runs_answered_take(server);
            runs_cut_short_take(server);
            stops_settled_take(server);
        }

        /// The runs that answered (`completed` transport entries): each
        /// one's end goes into its pending dispatch, its failure, if it
        /// failed, into the record, and its entry is released. The
        /// process of one that failed is replaced before it runs again
        /// (`Server.Processes.worker_process_replace`).
        fn runs_answered_take(server: *Server) void {
            // Bounded: each pass releases one entry.
            while (server.worker_dispatch.take_completed()) |entry| {
                const failed = run_answered(server, entry);
                const process = entry.owner;
                server.worker_dispatch.release(entry);
                if (failed) Server.Processes.worker_process_replace(server, process);
            }
        }

        /// A run that answered (`completed`): its end into its pending
        /// dispatch, its failure, if it failed, into the record. Whether
        /// it failed. The entry is the caller's to release.
        fn run_answered(server: *Server, entry: *const WorkerDispatch.Entry) bool {
            assert(entry.state == .completed);
            const id = entry.dispatch_id();
            // Pair: a run is sent from its pending dispatch, which
            // stays until an entry resolves it.
            const dispatch = server.pending_index.find(id).?;
            assert(dispatch.state == .running);
            assert(dispatch.reference == entry.reference);
            const call_ticks = entry.answered_tick -% entry.dispatched_tick;
            switch (entry.run_failure) {
                .none => switch (entry.result_kind) {
                    .none => run_end(server, id, .none, "", null, "", call_ticks),
                    .named => named_take(server, entry, call_ticks),
                    .threw => unreachable,
                },
                .threw => {
                    assert(entry.result_kind == .threw);
                    const text = entry.result_data_slice();
                    run_end(
                        server,
                        id,
                        .{ .failed = .{ .ended = .threw } },
                        "",
                        .worker_failed,
                        text[0..@min(text.len, protocol.failure_text_max)],
                        call_ticks,
                    );
                },
                // Not an answer: cut short (`runs_cut_short_take`).
                .queries_too_many, .query_malformed => unreachable,
                .answer_malformed => run_end(
                    server,
                    id,
                    .{ .failed = .{ .ended = .threw } },
                    "",
                    .answer_violation,
                    "",
                    call_ticks,
                ),
            }
            // Ended, and in the index until what it submits resolves
            // it (`submitted_start`, later in this poll).
            return server.pending_index.find(id).?.end == .failed;
        }

        /// The runs cut short (a query past the most, or a turn handed
        /// over with no QUERY of the run): ended as a run past its
        /// deadline is, on the server's word and not its process's
        /// (`run_stop`). Its process, still in the function, is not
        /// idle until it finishes, closes or is killed (I7, I8).
        fn runs_cut_short_take(server: *Server) void {
            // Bounded: each pass moves one entry out of `in_flight`.
            while (server.worker_dispatch.take_cut_short()) |entry| {
                assert(entry.state == .in_flight);
                assert(entry.cut_short());
                const cause: failure_record.Cause = switch (entry.run_failure) {
                    .queries_too_many => .worker_queries_too_many,
                    .query_malformed => .answer_violation,
                    .none, .threw, .answer_malformed => unreachable,
                };
                run_stop(
                    server,
                    entry,
                    .threw,
                    cause,
                    entry.answered_tick -% entry.dispatched_tick,
                );
            }
        }

        /// The stopped runs whose processes have finished with their
        /// slots (`done = g`, `WorkerDispatch.Entry.settled`): the entry
        /// is released, and the process replaced before it runs again: a
        /// run the server ended may have left timers and promises behind
        /// it that would reach into the next.
        fn stops_settled_take(server: *Server) void {
            // Bounded: each pass releases one entry.
            while (server.worker_dispatch.take_settled()) |entry| {
                assert(entry.state == .stopping);
                const process = entry.owner;
                server.worker_dispatch.release(entry);
                Server.Processes.worker_process_replace(server, process);
            }
        }

        const named_unknown_format = "worker .{s} named action {d} (.{s}), which its " ++
            "source does not name";
        const named_not_json_format = "worker .{s} named .{s} with data that is not JSON";

        comptime {
            var longest: usize = 0;
            for (std.meta.fieldNames(App.Operation)) |name| longest = @max(longest, name.len);
            // The text of a named operation refused (`named_take`) fits
            // a record's: two names, a number of five digits at most.
            assert(named_unknown_format.len + 2 * longest + 5 <= protocol.failure_text_max);
            assert(named_not_json_format.len + 2 * longest <= protocol.failure_text_max);
            // Every name the failure body may carry is within the bound
            // it is sized by (`protocol.worker_failure_body_max`).
            assert(longest <= protocol.operation_name_max);
        }

        /// A run that named an operation: taken if the worker's source
        /// names it (I6: `App.worker_names`, the build's table) and its
        /// data is JSON (`json_check.zig`), else the run failed
        /// (`answer_violation`): a value that is no operation, one this
        /// worker does not name, or data that is not JSON is one the
        /// SDK should have refused (`action.ts` writes the data with
        /// `JSON.stringify`). Data that is not JSON would fail the named
        /// operation and then its failure operation, which is given it
        /// as `named`, every time it was sent: a dispatch held for good.
        fn named_take(server: *Server, entry: *const WorkerDispatch.Entry, call_ticks: u32) void {
            assert(entry.result_kind == .named);
            assert(entry.run_failure == .none);
            assert(entry.result_operation != 0);
            const id = entry.dispatch_id();
            const worker: App.Operation = @enumFromInt(server.pending_index.find(id).?.operation);
            assert(worker.is_worker());
            const value = entry.result_operation;
            const target: ?App.Operation = std.meta.intToEnum(App.Operation, value) catch null;
            if (target) |operation| {
                if (App.worker_names(worker, operation) and
                    !json_check.valid(entry.result_data_slice()))
                {
                    var not_json_buf: [protocol.failure_text_max]u8 = undefined;
                    const not_json = std.fmt.bufPrint(&not_json_buf, named_not_json_format, .{
                        @tagName(worker),
                        @tagName(operation),
                    }) catch unreachable; // The comptime block above.
                    run_end(
                        server,
                        id,
                        .{ .failed = .{ .ended = .threw } },
                        "",
                        .answer_violation,
                        not_json,
                        call_ticks,
                    );
                    return;
                }
                if (App.worker_names(worker, operation)) {
                    // Pair: the build gives a worker only targets that
                    // can be submitted (I12).
                    assert(App.is_submitted(operation));
                    assert(operation.is_mutation());
                    run_end(
                        server,
                        id,
                        .{ .named = .{ .operation = value, .id = entry.result_id } },
                        entry.result_data_slice(),
                        null,
                        "",
                        call_ticks,
                    );
                    return;
                }
            }
            var text_buf: [protocol.failure_text_max]u8 = undefined;
            const text = std.fmt.bufPrint(&text_buf, named_unknown_format, .{
                @tagName(worker),
                value,
                if (target) |operation| @tagName(operation) else "none",
            }) catch unreachable; // The comptime block above.
            run_end(
                server,
                id,
                .{ .failed = .{ .ended = .threw } },
                "",
                .answer_violation,
                text,
                call_ticks,
            );
        }

        /// The end of one run: the pending dispatch is `ended` (I3:
        /// once), and the worker slot is done with it: nothing that
        /// arrives later for the run is read. A failed run has a
        /// failure record and a warning, `cause` saying why; any other
        /// end is not a failure, and has neither.
        fn run_end(
            server: *Server,
            id: pd.DispatchId,
            end: pd.PendingDispatch.End,
            data: []const u8,
            cause: ?failure_record.Cause,
            text: []const u8,
            call_ticks: u32,
        ) void {
            assert(id.valid());
            assert(text.len <= protocol.failure_text_max);
            assert((cause != null) == (end == .failed));
            if (cause == null) assert(text.len == 0);
            const dispatch = server.pending_index.find_mut(id).?;
            assert(dispatch.state == .running);
            assert(!dispatch.recovered);
            assert(!dispatch.in_slot);
            dispatch.end_set(end, data);
            assert(dispatch.state == .ended);
            // Recorded as it is set: a restart submits what the run came
            // to. A run that named none is resolved by entry 3 in the
            // poll that took it (`submitted_start`).
            if (end != .none) run_ended_append(server, dispatch);
            const worker: App.Operation = @enumFromInt(dispatch.operation);
            assert(worker.is_worker());
            switch (end) {
                .none => log.debug("ref={x:0>32}: worker .{s} (dispatch op={d} index={d}): " ++
                    "ended, naming no action", .{
                    dispatch.reference,
                    @tagName(worker),
                    id.op,
                    id.index,
                }),
                .named => |named| log.debug("ref={x:0>32}: worker .{s} (dispatch op={d} " ++
                    "index={d}): ended, naming .{s}", .{
                    dispatch.reference,
                    @tagName(worker),
                    id.op,
                    id.index,
                    @tagName(@as(App.Operation, @enumFromInt(named.operation))),
                }),
                .failed => {
                    Server.Failures.worker_run_failed(server, .{
                        .reference = dispatch.reference,
                        .operation = worker,
                        .dispatch_op = id.op,
                        .dispatch_index = id.index,
                        .attempt = 1,
                        .call_ticks = call_ticks,
                    }, cause.?, text);
                    log.mark.warn("ref={x:0>32}: worker failed: .{s} (dispatch op={d} " ++
                        "index={d}): {s}{s}{s}. Its failure action .{s} is submitted", .{
                        dispatch.reference,
                        @tagName(worker),
                        id.op,
                        id.index,
                        cause_said(cause.?),
                        if (text.len > 0) ": " else "",
                        text,
                        @tagName(App.worker_failure(worker)),
                    });
                },
            }
        }

        /// The dispatch's end into the log (entry 5), outside any
        /// transaction, at the server's time: a named end, a failure, or
        /// a named end failed for good with what it named
        /// (`end_fail_named`). With no log (test servers) nothing; with
        /// the log off it takes its place unwritten, and a restart ends
        /// the dispatch `no_answer`.
        fn run_ended_append(server: *Server, dispatch: *const pd.PendingDispatch) void {
            assert(dispatch.state == .ended);
            assert(dispatch.end != .none);
            assert(dispatch.reference != 0);
            const wal = server.wal orelse return;
            assert(server.state_machine.now_ms > 0);
            const op_before = wal.op;
            wal.append_run_ended(
                @enumFromInt(dispatch.operation),
                @divFloor(server.state_machine.now_ms, std.time.ms_per_s),
                dispatch.id,
                .{
                    .reference = dispatch.reference,
                    .end = dispatch.end,
                    .data = dispatch.end_data_slice(),
                },
                &server.wal_scratch,
            );
            // Pair: the entry appended is kind 5, naming this dispatch.
            assert(wal.op == op_before + 1);
        }

        /// Why a run failed, in the words of its warning.
        fn cause_said(cause: failure_record.Cause) []const u8 {
            return switch (cause) {
                .worker_failed => "it threw",
                .worker_deadline => "it ran past its timeout, and is stopped",
                .worker_process_ended => "its process ended while it ran",
                .worker_queries_too_many => "it asked more queries than a worker may",
                .answer_violation => "its answer is not one a worker may give",
                else => unreachable,
            };
        }

        /// Deadlines. A run past its timeout ends `no_answer` now (its
        /// failure operation can be submitted at once) and its process
        /// is told to stop (`run_stop`). A process that has not finished
        /// with its slot within the grace (`constants.worker_stop_grace_ticks`) is
        /// killed: asked for once (I9), and its connection's close frees
        /// the entry (`workers_of_ended_process`).
        pub fn check_worker_deadlines(server: *Server) void {
            assert(server.sidecar_bus_wired);
            // Bounded: each pass moves one entry out of `in_flight`.
            while (server.worker_dispatch.expire_past_deadline(server.tick_count)) |entry| {
                assert(entry.state == .in_flight);
                const id = entry.dispatch_id();
                const worker: App.Operation =
                    @enumFromInt(server.pending_index.find(id).?.operation);
                assert(entry.timeout_ticks == App.worker_timeout_ticks(worker));
                const call_ticks = server.tick_count -% entry.dispatched_tick;
                assert(call_ticks >= entry.timeout_ticks);
                run_stop(server, entry, .no_answer, .worker_deadline, call_ticks);
            }
            // Bounded: each pass marks one entry `kill_asked`.
            while (server.worker_dispatch.stop_overdue(server.tick_count)) |entry| {
                assert(entry.state == .stopping);
                assert(entry.kill_asked);
                // The run's end is its deadline, or a query cut short;
                // the words are the deadline's, which
                // `project_tests.zig` waits for.
                log.mark.warn("ref={x:0>32}: worker process {d}: did not stop within {d} ms " ++
                    "of its run's deadline: it is killed", .{
                    entry.reference,
                    entry.owner,
                    @as(u64, constants.worker_stop_grace_ticks) * constants.tick_ms,
                });
                Server.Processes.sidecar_kill_ask(server, entry.owner);
            }
        }

        /// The server ends a run without its process's word: its
        /// deadline passed, or it asked a query past its most, or handed
        /// the turn over with no QUERY. One way, whatever the reason: the
        /// run's end (failed, `ended`, with `cause` in its record), then
        /// its stop (`WorkerDispatch.stop`, `cancel = g`), and the entry
        /// waits, `stopping`, for the process to finish with its slot
        /// (`done = g`), close or be killed. Never released here: the process
        /// may still be in the run's function (I7, I8).
        fn run_stop(
            server: *Server,
            entry: *WorkerDispatch.Entry,
            ended: protocol.WorkerEnded,
            cause: failure_record.Cause,
            call_ticks: u32,
        ) void {
            assert(entry.state == .in_flight);
            comptime assert(constants.worker_stop_grace_ticks > 0);
            const end: pd.PendingDispatch.End = .{ .failed = .{ .ended = ended } };
            run_end(server, entry.dispatch_id(), end, "", cause, "", call_ticks);
            server.worker_dispatch.stop(
                entry,
                server.tick_count,
                constants.worker_stop_grace_ticks,
            );
            assert(entry.state == .stopping);
            assert(!server.worker_dispatch.idle(entry.owner));
        }

        /// Submit the operations of ended runs: for each dispatch that
        /// is owed (`PendingDispatch.owed`: ended, in no slot, not
        /// held), oldest dispatched first, by its id
        /// (the op of the log entry that dispatched it, then its place
        /// there: `submitted_next`), not by the index's order. Runs
        /// that named none first: each is resolved by entry 3, and
        /// nothing runs. Any other takes an idle pipeline slot and a ready request
        /// process, and joins the mutations' queue with its time
        /// (`Mutations.join`), as a request over two round trips does.
        /// With either missing, or a mutation that needs the queue empty
        /// waiting for that, it waits, and is tried again on the next
        /// poll or when a mutation ends. With the queue empty it goes
        /// before that one. Nothing while the log is off (`log_off`).
        /// Called where a slot or a process may have come free
        /// (`poll_sidecar`, `Mutations.resume_waiting`).
        pub fn submitted_start(server: *Server) void {
            assert(server.sidecar_bus_wired);
            assert(!server.commit_dispatch_entered);
            if (comptime !App.has_workers) return;
            if (log_off(server)) return;
            // Runs that named none need neither a slot nor a process:
            // resolved first, so that none waits behind an operation
            // that does. Bounded: each pass resolves one, and the last
            // finds none.
            for (0..server.pending_index.entries.len + 1) |_| {
                const dispatch = submitted_next(server, .none) orelse break;
                log.debug("worker op={d} index={d}: named no action: resolved", .{
                    dispatch.id.op,
                    dispatch.id.index,
                });
                // A copy: `dispatch.id` is in the index, which the
                // resolve reorders, and Zig may pass an argument by
                // reference.
                const id: pd.DispatchId = .{ .op = dispatch.id.op, .index = dispatch.id.index };
                dispatch_end(server, id, .run_named_none);
                // Its entry was the log's last.
                if (log_off(server)) return;
            } else unreachable;
            // Bounded: each pass puts one in a slot, which is not
            // looked at again.
            for (0..server.pending_index.entries.len) |_| {
                if (submitted_held(server)) return;
                const dispatch = submitted_next(server, .operation) orelse return;
                assert(dispatch.owed());
                assert(dispatch.end != .none);
                if (!submitted_send(server, dispatch)) return;
                assert(dispatch.in_slot);
            }
        }

        /// Mutations are in flight, and one that needs them to end waits
        /// for it: a submitted operation joins the queue after that one.
        fn submitted_held(server: *const Server) bool {
            return server.mutation_queue.count > 0 and Server.Mutations.barrier_waits(server);
        }

        /// The oldest owed dispatch whose run named none, or the oldest
        /// whose did not (or failed), or null.
        fn submitted_next(
            server: *Server,
            comptime kind: enum { none, operation },
        ) ?*pd.PendingDispatch {
            const index = &server.pending_index;
            var oldest: ?*pd.PendingDispatch = null;
            for (index.entries[0..index.len]) |*dispatch| {
                if (!dispatch.owed()) continue;
                if ((dispatch.end == .none) != (kind == .none)) continue;
                if (oldest) |other| {
                    if (!dispatch.id.older(other.id)) continue;
                }
                oldest = dispatch;
            }
            return oldest;
        }

        /// The operation submitted for an ended run, in an idle slot:
        /// the one the run named, with its id and data, or the worker's
        /// failure operation, with the dispatched id and the failure
        /// data (`submitted_message`). Its first CALL is
        /// `submitted_prefetch`, whose RESULT is its prefetch's
        /// declarations (`submitted_prefetch_result`); from there it
        /// goes the way a request's does after its route result
        /// (`.execute_route_prefetch`). False, with nothing taken, when
        /// no slot is idle, no request process is ready, or the bus has
        /// no room; true with the CALL out.
        fn submitted_send(server: *Server, dispatch: *pd.PendingDispatch) bool {
            assert(dispatch.owed());
            assert(dispatch.end != .none);
            assert(dispatch.reference != 0);
            assert(!log_off(server));
            assert(!submitted_held(server));
            // Read-only scans and checks first: on a miss nothing is
            // taken, and no log (every slot busy is ordinary load, a
            // sidecar that is down misses every time, and this runs on
            // each pass of the event loop).
            const slot = server.acquire_idle_slot() orelse return false;
            const channel = server.ready_channel() orelse return false;
            const bus = &server.shm_bus;
            if (!bus.is_connection_ready(0) or !bus.can_send_to(0)) return false;
            assert(slot.stage == .idle);
            assert(slot.kind == .none);
            assert(slot.channel == null);
            assert(channel.role == .requests);

            assert(!slot.msg_set);
            const body_len = submitted_message(dispatch, slot.msg_memory);
            submitted_slot_take(server, slot, channel, dispatch, body_len);
            const msg = slot.msg();
            assert(dispatch.in_slot);

            const sd = @import("sidecar_dispatch.zig");
            // The largest CALL fits the bus's frame.
            comptime assert(sd.call_header_size(sd.submitted_prefetch_name) +
                sd.submitted_prefetch_args_max(App.body_max) <= protocol.frame_max);
            const request_id = server.sidecar_next_request_id;
            server.sidecar_next_request_id +%= 1;
            const slot_index = server.slot_index(slot);
            // The bus was ready and had room (above, and nothing has
            // sent since), so its slot has a request area.
            const slot_buf = bus.get_slot_request_buf(slot_index).?;
            const frame_len = sd.build_submitted_prefetch_frame(slot_buf, request_id, &.{
                .context = Server.operation_context(slot),
                .operation = @intFromEnum(msg.operation),
                .id = msg.id,
                .body = msg.body[0..body_len],
            });
            bus.finalize_slot_send(slot_index, @intCast(frame_len), channel.process);
            slot.sidecar.request_id = request_id;
            Server.Failures.call_sent(slot, .route_prefetch_pending);
            slot.stage = .route_prefetch_pending;
            server.tracer.start(.{ .pipeline_stage = .{
                .stage = .route_prefetch_pending,
                .slot = slot_index,
                .op = null,
            } });
            return true;
        }

        /// The message of the operation submitted for `dispatch` into
        /// `msg`, and its body's length:
        ///
        /// |           | named                | failed                        |
        /// |-----------|----------------------|-------------------------------|
        /// | operation | the one named        | `App.worker_failure(worker)`  |
        /// | id        | the one named        | the dispatched id             |
        /// | body      | the run's data       | `pd.failure_body_build(...)`  |
        ///
        /// A failure that follows a named operation that did not commit
        /// carries what was named (`named` in the body, gap 2).
        fn submitted_message(dispatch: *const pd.PendingDispatch, msg: *App.Message) usize {
            assert(dispatch.state == .ended);
            const worker: App.Operation = @enumFromInt(dispatch.operation);
            assert(worker.is_worker());
            var failure_body: [protocol.worker_failure_body_max]u8 = undefined;
            var operation: App.Operation = .root;
            var id: u128 = 0;
            const body: []const u8 = switch (dispatch.end) {
                .none => unreachable,
                .named => |named| body: {
                    operation = @enumFromInt(named.operation);
                    id = named.id;
                    break :body dispatch.end_data_slice();
                },
                .failed => |failed| body: {
                    operation = App.worker_failure(worker);
                    id = dispatch.entity_id();
                    const named: ?pd.FailureNamed = if (failed.named) |call| .{
                        .operation = @tagName(@as(App.Operation, @enumFromInt(call.operation))),
                        .id = call.id,
                        .data = dispatch.end_data_slice(),
                    } else null;
                    const len = pd.failure_body_build(
                        &failure_body,
                        dispatch.name_slice(),
                        failed.ended,
                        dispatch.body_slice(),
                        named,
                    );
                    break :body failure_body[0..len];
                },
            };
            // I5: what may be submitted. I11: the body fits.
            assert(App.is_submitted(operation));
            assert(operation.is_mutation());
            assert(!operation.is_worker());
            assert(!App.is_cron(operation));
            // I11: the body fits: the framework sizes a project's message
            // for the largest failure body (`app.zig`).
            comptime assert(App.body_max >= protocol.worker_failure_body_max);
            assert(body.len <= App.body_max);
            msg.set_bytes(operation, id, body);
            return body.len;
        }

        /// Take `slot`, whose memory holds the message
        /// (`submitted_message`), for the operation submitted for
        /// `dispatch`: no connection, no identity, no route (I5); its own time,
        /// reference and seed, as a cron's run takes them; the dispatch
        /// it resolves, which no other slot serves (I4).
        fn submitted_slot_take(
            server: *Server,
            slot: *PipelineSlot,
            channel: *SidecarChannel,
            dispatch: *pd.PendingDispatch,
            body_len: usize,
        ) void {
            assert(slot.stage == .idle);
            assert(!dispatch.in_slot);
            assert(body_len <= App.body_max);
            slot.kind = .submitted;
            slot.channel = channel;
            slot.pending_since = server.tick_count;
            // An operation of its own, with its own time. It writes, and
            // reads its rows after its first CALL.
            assert(slot.now_us == 0);
            slot.now_us = server.state_machine.now_us;
            Server.Failures.slot_reference_take(server, slot);
            Server.Mutations.join(server, slot);
            assert(!slot.msg_set);
            slot.msg_set = true;
            const msg = slot.msg();
            slot.sidecar.operation = msg.operation;
            slot.sidecar.is_mutation = true;
            slot.sidecar.body_len = @intCast(body_len);
            slot.sidecar.worker_completes_op = dispatch.id.op;
            slot.sidecar.worker_completes_index = dispatch.id.index;
            slot.sidecar.worker_failure = dispatch.end == .failed;
            // Its number among this server's submissions for the
            // dispatch: the record's attempt.
            dispatch.submissions +|= 1;
            slot.sidecar.worker_attempt = dispatch.submissions;
            dispatch.in_slot = true;
            assert(slot.connection == null);
            assert(slot.identity == null);
            assert(!slot.sidecar.route_requested);
            log.debug("ref={x:0>32}: worker .{s} (dispatch op={d} index={d}): submits .{s}", .{
                slot.reference,
                @tagName(@as(App.Operation, @enumFromInt(dispatch.operation))),
                dispatch.id.op,
                dispatch.id.index,
                @tagName(msg.operation),
            });
        }

        /// The RESULT of a submitted operation's `submitted_prefetch`
        /// CALL: its prefetch's declarations. Null when taken: the slot
        /// goes on to `.execute_route_prefetch`, where it waits for the
        /// mutation turn as a routed mutation does. Otherwise what the
        /// slot is cancelled with (`shm_route_result`).
        pub fn submitted_prefetch_result(
            server: *Server,
            slot: *PipelineSlot,
            data: []const u8,
        ) ?CancelOutcome {
            assert(slot.kind == .submitted);
            assert(slot.stage == .route_prefetch_pending);
            assert(slot.sidecar.is_mutation);
            assert(slot.sidecar.worker_completes_op != 0);
            assert(Server.Mutations.queued(server, slot));
            assert(slot.msg().operation == slot.sidecar.operation);
            if (SidecarAnswer.parse_submitted_prefetch(
                &slot.sidecar,
                data,
                slot.reference,
            )) |refusal| {
                return switch (refusal) {
                    .violation => .violation,
                    .failed => .failed,
                };
            }
            return null;
        }

        /// The slot of a submitted operation is being let go and did not
        /// commit: decide what becomes of its dispatch, by why
        /// (`cause`, the one its failure record and warning give), by
        /// the cause's kind (`failure_record.kind_of`), the one table
        /// the record uses too (`docs/internal/lifecycles.md`):
        ///
        /// | why                     | failure operation    | named operation          |
        /// |-------------------------|----------------------|--------------------------|
        /// | not its doing (infra.)  | lost: sent again; at | lost: sent again; at the |
        /// |                         | the most, held       | most, `end_fail_named`   |
        /// | `no_log`                | waits for a restart  | waits for a restart      |
        /// | answered and refused    | held                 | `end_fail_named`         |
        ///
        /// The time limit is not its doing: one request process runs
        /// many CALLs on one thread, and the slot that takes the blame
        /// need not be the one at fault. Never `no_room`: its operation
        /// takes the place of the dispatch it resolves
        /// (`dispatches_have_room`), so no row of the table leaves the
        /// dispatch waiting for another's end. Called by `cancel_slot`,
        /// before the reset (`pipeline_reset` asserts it was).
        pub fn submitted_let_go(
            server: *Server,
            slot: *PipelineSlot,
            cause: failure_record.Cause,
        ) void {
            assert(slot.kind == .submitted);
            assert(slot.sidecar.worker_completes_op != 0);
            assert(!slot.sidecar.worker_committed);
            const id: pd.DispatchId = .{
                .op = slot.sidecar.worker_completes_op,
                .index = slot.sidecar.worker_completes_index,
            };
            const dispatch = server.pending_index.find_mut(id).?;
            assert(dispatch.state == .ended);
            assert(dispatch.end != .none);
            // I4: this slot is the one that serves it.
            assert(dispatch.in_slot);
            assert(!dispatch.held);
            assert((dispatch.end == .failed) == slot.sidecar.worker_failure);
            dispatch.in_slot = false;
            switch (cause) {
                // Its operation takes the place it resolves.
                .no_room => unreachable,
                // Nothing is sent while the log is off: the restart
                // sends it (`log_off`).
                .no_log => assert(log_off(server)),
                else => switch (failure_record.kind_of(cause)) {
                    .infrastructure => submitted_lost(server, slot, dispatch, cause),
                    .application, .limit, .protocol => submitted_refused(server, slot, dispatch),
                },
            }
            assert(!dispatch.in_slot);
            dispatch.invariants();
        }

        /// Lost, not by its doing: sent again, until the second loss.
        fn submitted_lost(
            server: *Server,
            slot: *const PipelineSlot,
            dispatch: *pd.PendingDispatch,
            cause: failure_record.Cause,
        ) void {
            // A slot's causes of this kind: a CALL not sent, its process
            // closed or past the time limit, the marker not written.
            assert(cause == .send_failed or cause == .sidecar_closed or
                cause == .time_limit or cause == .commit_failed);
            assert(dispatch.lost < constants.submitted_lost_max);
            dispatch.lost += 1;
            if (dispatch.lost < constants.submitted_lost_max) {
                log.mark.warn("ref={x:0>32}: .{s} for worker .{s} (dispatch op={d} " ++
                    "index={d}) was lost ({s}), {d} of {d}: it is sent again", .{
                    slot.reference,
                    @tagName(slot.sidecar.operation),
                    @tagName(@as(App.Operation, @enumFromInt(dispatch.operation))),
                    dispatch.id.op,
                    dispatch.id.index,
                    @tagName(cause),
                    dispatch.lost,
                    constants.submitted_lost_max,
                });
                return;
            }
            submitted_refused(server, slot, dispatch);
        }

        /// Answered and refused, or lost for the last time: a named
        /// operation's run ends `operation_failed`, with what it named
        /// kept, and its failure operation is owed; a failure operation
        /// is held.
        fn submitted_refused(
            server: *Server,
            slot: *const PipelineSlot,
            dispatch: *pd.PendingDispatch,
        ) void {
            const worker: App.Operation = @enumFromInt(dispatch.operation);
            switch (dispatch.end) {
                .none => unreachable,
                .named => |named| {
                    assert(!slot.sidecar.worker_failure);
                    assert(@intFromEnum(slot.sidecar.operation) == named.operation);
                    dispatch.end_fail_named();
                    run_ended_append(server, dispatch);
                    log.mark.warn("ref={x:0>32}: .{s}, named by worker .{s} (dispatch op={d} " ++
                        "index={d}), did not commit: its failure action .{s} is submitted " ++
                        "in its place, given what was named", .{
                        slot.reference,
                        @tagName(slot.sidecar.operation),
                        @tagName(worker),
                        dispatch.id.op,
                        dispatch.id.index,
                        @tagName(App.worker_failure(worker)),
                    });
                },
                .failed => |failed| {
                    assert(slot.sidecar.worker_failure);
                    assert(slot.sidecar.operation == App.worker_failure(worker));
                    const fingerprint = slot.channel.?.handlers_fingerprint;
                    dispatch.hold(fingerprint);
                    // An error: a failure that is not recorded yet. Its
                    // worker may have done its work. A test that makes
                    // this happen expects it by its mark (`marks.zig`);
                    // the slot's failure record says why it was refused.
                    log.mark.err("ref={x:0>32}: dispatch held: worker .{s} (dispatch op={d} " ++
                        "index={d}) ended {s}, and its failure action .{s} did not " ++
                        "commit. It is sent again when request processes with other code " ++
                        "pair (handlers={x:0>32} refused it), or the server restarts", .{
                        slot.reference,
                        @tagName(worker),
                        dispatch.id.op,
                        dispatch.id.index,
                        @tagName(failed.ended),
                        @tagName(slot.sidecar.operation),
                        fingerprint,
                    });
                },
            }
        }

        /// A request process paired with the handlers' fingerprint
        /// `fingerprint`: every dispatch held by a process with other
        /// code is released, and its failure operation is owed again
        /// (`PendingDispatch.release`): a deploy, or a `dev` edit, that
        /// fixes it records the failure, with no restart.
        pub fn held_release(server: *Server, fingerprint: u128) void {
            const index = &server.pending_index;
            for (index.entries[0..index.len]) |*dispatch| {
                if (!dispatch.held) continue;
                if (dispatch.held_fingerprint == fingerprint) continue;
                log.mark.info("ref={x:0>32}: dispatch released: worker .{s} (dispatch op={d} " ++
                    "index={d}): a request process with other code paired " ++
                    "(handlers={x:0>32}): its failure action is sent again", .{
                    dispatch.reference,
                    @tagName(@as(App.Operation, @enumFromInt(dispatch.operation))),
                    dispatch.id.op,
                    dispatch.id.index,
                    fingerprint,
                });
                dispatch.release();
            }
        }

        /// No dispatch is owed that `submitted_send` could send now:
        /// after `submitted_start`, an owed dispatch implies that a
        /// mutation waits for those in flight to end, no pipeline slot
        /// is idle, no request process is ready, the bus cannot take the
        /// CALL, or the log is off. Needs no history.
        pub fn submitted_owed_check(server: *Server) void {
            comptime assert(constants.verify);
            if (comptime !App.has_workers) return;
            const index = &server.pending_index;
            const owed = for (index.entries[0..index.len]) |*dispatch| {
                if (dispatch.owed()) break dispatch;
            } else return;
            if (log_off(server)) return;
            assert(owed.end != .none); // Resolved by `submitted_start`.
            if (submitted_held(server)) return;
            const bus = &server.shm_bus;
            assert(server.acquire_idle_slot() == null or server.ready_channel() == null or
                !bus.is_connection_ready(0) or !bus.can_send_to(0));
        }

        /// A dispatch resolved by an entry of its own, outside any
        /// operation's transaction: entry 3 (its run named none).
        /// Written in the log, so that a restart does not end it again,
        /// and resolved (I1). When the log stops taking writes at this
        /// one, it is not resolved: nothing worker-related takes effect
        /// without its entry, and the next start ends it as one the log
        /// left unfinished.
        fn dispatch_end(server: *Server, id: pd.DispatchId, end: wal_file.DispatchEnd) void {
            assert(end == .run_named_none);
            const dispatch = server.pending_index.find(id).?;
            assert(dispatch.state == .ended);
            assert(!dispatch.in_slot);
            assert(dispatch.end == .none);
            assert(!log_off(server));
            const worker: App.Operation = @enumFromInt(dispatch.operation);
            if (server.wal) |wal| {
                // Not an operation's: the server's own record, at the
                // server's time.
                assert(server.state_machine.now_ms > 0);
                wal.append_dispatch_end(
                    worker,
                    @divFloor(server.state_machine.now_ms, std.time.ms_per_s),
                    id,
                    end,
                    &server.wal_scratch,
                );
                if (wal.disabled) return;
            }
            server.pending_index.resolve(id);
            assert(server.pending_index.find(id) == null);
        }

        /// Start the cron that is due, if one is and it can run now:
        /// a sidecar is ready, no cron runs (one at a time, server
        /// wide), an idle slot is free and, for a cron that writes, no
        /// mutation is in flight. Otherwise it stays due, and nothing
        /// is taken. Tried where a submitted operation is, after it
        /// (`poll_sidecar`, `Mutations.resume_waiting`), and before the
        /// requests that wait to join the mutations' queue. A cron that
        /// writes and finds mutations in flight keeps others from joining
        /// them (`mutation_cron_waits`): it would otherwise wait for as
        /// long as requests keep coming.
        pub fn cron_try_start(server: *Server) void {
            assert(server.sidecar_bus_wired);
            assert(!server.commit_dispatch_entered);
            if (comptime App.crons.len == 0) return;
            server.mutation_cron_waits = false;
            const index = server.cron_schedule.next(server.tick_count) orelse return;
            const operation = App.crons[index];
            if (operation.is_mutation() and server.mutation_queue.count > 0) {
                server.mutation_cron_waits = true;
                return;
            }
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
            assert(slot.now_us == 0);
            slot.now_us = server.state_machine.now_us;
            Server.Failures.slot_reference_take(server, slot);
            if (operation.is_mutation()) Server.Mutations.join_with_turn(server, slot);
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
            assert(!slot.msg_set);
            const msg = slot.msg_memory;
            msg.set_bytes(operation, 0, "");

            const sd = @import("sidecar_dispatch.zig");
            const rows = server.call_rows.acquire(u8, HandleRender.rows_max);
            defer server.call_rows.release(u8, rows);

            var params_buf: [sd.handle_render_params_max]u8 = undefined;
            const no_path_params: @import("parse.zig").RouteParams = .{};
            var failure: Server.Prefetch.Failure = .{};
            const prefetched = Server.Prefetch.execute_prefetch_queries(
                server.state_machine.storage,
                spec,
                msg,
                &Server.operation_context(slot),
                &no_path_params,
                "",
                "",
                rows[0..HandleRender.rows_max],
                &params_buf,
                slot.reference,
                &failure,
            );
            const sent = if (prefetched) |result| server.send_combined_for_slot(
                slot,
                null,
                rows[0..result.rows_len],
                result.row_set_count,
            ) else false;
            if (!sent) {
                Server.Failures.cron_unsent(
                    server,
                    slot,
                    operation,
                    if (prefetched == null) failure.told() else .{ .cause = .send_failed },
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
    };
}
