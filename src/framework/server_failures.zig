//! The server's side of the failure record (`failure_record.zig`): the
//! reference each operation takes with its slot, the one log line every
//! failure gets, and the record a failed request leaves, written where
//! the slot is given up on (`cancel_slot`). Its own file because
//! `server.zig` is near the blob limit. Functions that take the server
//! (`Server.Failures`).
//!
//! Where a failure is answered without a slot (no sidecar ready, every
//! slot stuck: `dispatch_sidecar`), there is no reference: its page has
//! none, and no record is written.
//!
//! In this step only a request's failure is recorded. A worker's run, a
//! worker's completion, a cron's run and a stream's render take a
//! reference and get the line, and no record yet: `record_wanted` is
//! where they are let in.

const std = @import("std");
const assert = std.debug.assert;
const marks = @import("marks.zig");
const failure_record = @import("failure_record.zig");
const protocol = @import("protocol.zig");
const server_file = @import("server.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

const CancelOutcome = server_file.CancelOutcome;
const CommitStage = server_file.CommitStage;

pub fn ServerFailuresType(comptime App: type, comptime Server: type) type {
    return struct {
        const PipelineSlot = Server.PipelineSlot;

        /// Why a slot is given up on: the cause, and the sidecar's own
        /// text when it answered with the failure flag.
        pub const Failure = struct {
            cause: failure_record.Cause,
            text: []const u8 = "",
        };

        comptime {
            // Every stage but idle has its number in the record.
            for (std.enums.values(CommitStage)) |stage| {
                if (stage == .idle) continue;
                assert(@hasField(failure_record.Stage, @tagName(stage)));
            }
            assert(std.enums.values(failure_record.Stage).len ==
                std.enums.values(CommitStage).len - 1);
            assert(@sizeOf(App.Operation) <= @sizeOf(protocol.OperationValue));
        }

        /// A new reference, for a slot being taken: from the server's
        /// random source (the state machine's, seeded at start and by
        /// the simulation's seed), so a simulation is the same for its
        /// seed. Never zero: zero is an idle slot's.
        pub fn reference_take(server: *Server) u128 {
            while (true) {
                const reference = server.state_machine.prng.int(u128);
                @import("stdx").maybe(reference == 0);
                if (reference != 0) return reference;
            }
        }

        /// The operation a failure is of. The slot names it, but for a
        /// request whose operation the sidecar was to decide: a CALL
        /// of two round trips (the slot's is still the root), or of one
        /// whose route the sidecar was asked to run (the slot's is the
        /// server's guess, and another operation's route may have taken
        /// it). There the sidecar's failure text names it, as its SDK
        /// writes every failure of a phase: `[phase] .operation: why`.
        /// Used for the log and the record only, never to dispatch: a
        /// text that names no operation leaves the slot's.
        pub fn operation_of(slot: *const PipelineSlot, text: []const u8) App.Operation {
            assert(slot.stage != .idle);
            if (slot.channel == null) return if (slot.msg) |msg| msg.operation else .root;
            const named = slot.sidecar.operation;
            if (named != .root and !slot.sidecar.route_requested) return named;
            return text_operation(text) orelse named;
        }

        /// The operation a sidecar's failure text begins with
        /// (`[phase] .operation: `), or null.
        fn text_operation(text: []const u8) ?App.Operation {
            if (text.len == 0 or text[0] != '[') return null;
            const phase_end = std.mem.indexOf(u8, text, "] .") orelse return null;
            // A phase is a word: route, prefetch, handle, render.
            if (phase_end > "prefetch".len + 1) return null;
            const name_start = phase_end + "] .".len;
            const name_end = std.mem.indexOfScalarPos(u8, text, name_start, ':') orelse
                return null;
            return std.meta.stringToEnum(App.Operation, text[name_start..name_end]);
        }

        /// Why a sidecar could not answer, as it said. The client is
        /// told only that it failed (`failure_page.zig`); the reason is
        /// for whoever runs the server, and this log is where the
        /// reasons of every process are read together. A sidecar's own
        /// output may go nowhere.
        pub fn sidecar_failed_log(slot: *const PipelineSlot, text: []const u8) void {
            assert(slot.reference != 0);
            assert(text.len <= protocol.failure_text_max);
            log.mark.warn("ref={x:0>32}: sidecar failed: .{s} ({s}): {}", .{
                slot.reference,
                @tagName(operation_of(slot, text)),
                @tagName(slot.stage),
                std.zig.fmtEscapes(if (text.len > 0) text else "no reason given"),
            });
        }

        /// A slot given up on, before its client is answered and the
        /// slot reset: the one line every failure gets, with its
        /// reference, and a failed request's record. `unmapped` is not
        /// a failure: the request is one the app does not accept.
        pub fn slot_failed(
            server: *Server,
            slot: *const PipelineSlot,
            outcome: CancelOutcome,
            failure_maybe: ?Failure,
        ) void {
            assert(slot.stage != .idle);
            assert(slot.reference != 0);
            // Pair: `unmapped` is the one outcome with no cause.
            assert((outcome == .unmapped) == (failure_maybe == null));
            const failure = failure_maybe orelse return;
            if (failure.text.len > 0) assert(failure.cause == .sidecar_failed);
            const operation = operation_of(slot, failure.text);
            log.mark.warn("ref={x:0>32}: given up: {s} .{s} at {s}: {s} ({s}), {s}", .{
                slot.reference,
                @tagName(slot.kind),
                @tagName(operation),
                @tagName(slot.stage),
                @tagName(failure.cause),
                @tagName(failure_record.kind_of(failure.cause)),
                @tagName(outcome),
            });
            if (!record_wanted(server, slot)) return;
            const writer = server.failures orelse return;
            const record = record_build(server, slot, operation, outcome, failure);
            switch (writer.write(&record)) {
                .written => server.tracer.count(.failure_records_written, 1),
                .dropped => server.tracer.count(.failure_records_dropped, 1),
                .unwritten => server.tracer.count(.failure_records_unwritten, 1),
            }
        }

        /// Whether this failure is recorded in this step: a request's,
        /// answered with the failure page. A stream's first render is
        /// told to ask again, not given the page; it is recorded with
        /// the streams' re-renders, workers and crons, in the next step.
        fn record_wanted(server: *const Server, slot: *const PipelineSlot) bool {
            switch (slot.kind) {
                .request => {},
                .worker_completion, .cron, .stream => return false,
                .none => unreachable,
            }
            const conn = slot.connection.?;
            return server.live.place_of(server.connections, conn) == .none;
        }

        fn record_build(
            server: *const Server,
            slot: *const PipelineSlot,
            operation: App.Operation,
            outcome: CancelOutcome,
            failure: Failure,
        ) failure_record.Record {
            assert(slot.kind == .request);
            assert(slot.now_ms > 0);
            var record = failure_record.Record{
                .reference = slot.reference,
                .time_ms = slot.now_ms,
                .slot_kind = .request,
                .operation = @intFromEnum(operation),
                .stage = stage_of(slot.stage),
                .cause = failure.cause,
                .outcome = outcome_of(outcome),
                .failure_text = failure.text,
            };
            if (record.outcome == .saved_not_shown) {
                // The log entry the writes went into: the last appended,
                // in this dispatch (`commit_handle`, then `commit_render`).
                if (server.wal) |wal| {
                    assert(wal.op > 1);
                    record.applied_op = wal.op - 1;
                    if (!wal.disabled) record.applied_checksum = wal.parent;
                }
            }
            // A Zig handler has no frame (`docs/plans/developer-primitives.md`).
            if (slot.channel != null) {
                assert(server.sidecar_bus_wired);
                const index = server.slot_index(slot);
                const frames = server.shm_bus.frames(index, slot.sidecar.request_id);
                record.call = frames.call;
                record.answer = frames.answer;
            }
            return record;
        }

        /// The cause of a sidecar's answer refused when it was read
        /// (`parse_combined_result_into_slot`, a two-trip route result).
        pub fn refused_cause(outcome: CancelOutcome) failure_record.Cause {
            return switch (outcome) {
                .violation => .answer_violation,
                .failed => .answer_over_limit,
                .no_room => .no_room,
                .no_log => .no_log,
                .unmapped, .nothing_applied, .saved_not_shown => unreachable,
            };
        }

        /// The cause of a Zig handle refused (`native_handle_refused`).
        pub fn native_cause(outcome: CancelOutcome) failure_record.Cause {
            return switch (outcome) {
                .failed => .handle_refused,
                .no_room => .no_room,
                .no_log => .no_log,
                .unmapped, .nothing_applied, .saved_not_shown, .violation => unreachable,
            };
        }

        fn stage_of(stage: CommitStage) failure_record.Stage {
            return switch (stage) {
                .idle => unreachable,
                inline else => |stage_comptime| @field(
                    failure_record.Stage,
                    @tagName(stage_comptime),
                ),
            };
        }

        fn outcome_of(outcome: CancelOutcome) failure_record.Outcome {
            return switch (outcome) {
                .unmapped => unreachable,
                .nothing_applied, .no_room => .nothing_applied,
                .failed, .violation, .no_log => .failed,
                .saved_not_shown => .saved_not_shown,
            };
        }

        /// The tick's end for the record: a tick's drops are said in one
        /// line (`Writer.tick`); each was counted when it was dropped.
        pub fn tick(server: *Server) void {
            const writer = server.failures orelse return;
            const dropped = writer.tick();
            assert(dropped <= writer.dropped);
        }
    };
}
