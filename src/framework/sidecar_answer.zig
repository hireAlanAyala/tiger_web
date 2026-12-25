//! Reads what a sidecar answered, out of the bytes of its RESULT, into
//! the slot's sidecar state: the handle answer (status, session change,
//! writes, dispatches, the render's list of items, whose html items are
//! the page) and the route result of a two-trip
//! prefetch (operation, id, body, declarations). An answer is refused
//! whole, with a warning, and nothing of it is applied. Stage
//! transitions, and every check that needs the server (room in the
//! pending index, the large response buffers, the page's size against
//! its connection), are the server's (`server.zig`).
const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const constants = @import("constants.zig");
const checksum = @import("checksum.zig").checksum;
const FailureCause = @import("failure_record.zig").Cause;
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.sidecar_answer));

/// The most of an unknown status an answer names that its record and log
/// line show. A status the build reads is a name a developer wrote, far
/// shorter; one that is longer is no status, and its beginning tells it.
const status_shown_max = 64;

/// The most bytes a refusal's own text takes (`Slot.refusal_text`), of
/// the `protocol.failure_text_max` a record holds: the longest operation
/// name, the sentence, and a status cut to `status_shown_max`. It is in
/// every slot.
const refusal_text_max = 512;

/// The most bytes one field of a slot takes (`Slot`), which is written
/// whole for every request. The refusal's own text: the one array a slot
/// keeps, because it is small and most of a buffer's pointer, length and
/// place in `Slot.Buffers` would be spent to save writing it.
const slot_field_size_max = refusal_text_max;

comptime {
    const protocol = @import("protocol.zig");
    assert(refusal_text_max <= protocol.failure_text_max);
    assert(refusal_text_max >= protocol.operation_name_max + status_shown_max + 128);
}

pub fn SidecarAnswerType(comptime App: type) type {
    return struct {
        /// The most bytes of a handle answer: the data of a handle
        /// RESULT (status, session change, writes, dispatches, page),
        /// as `parse_handle_answer` copies it into a slot.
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
        /// What it costs: these bytes for every pipeline slot
        /// (`Slot.Buffers`), 1,048,536 at the default 4 slots and
        /// 8,388,288 (8 MiB) at the most a build allows, 32. On the
        /// heap, allocated once at startup (`pipeline_slot_memory` in
        /// `server.zig`).
        pub const handle_answer_max: u32 = proto_limits.frame_max - proto_limits.result_prefix_size;
        const proto_limits = @import("protocol.zig");

        comptime {
            assert(handle_answer_max == 262_134);
            // A log entry holds the writes and dispatches of any answer.
            assert(handle_answer_max <= @import("wal.zig").body_max);
        }

        /// Per-slot sidecar state — comptime-empty in pure-native deployments.
        /// Validity is encoded in `slot.stage` (per Decision Q1 revised:
        /// stage-encoded validity, not tagged-union variant). Sidecar
        /// stages (`handle_pending`, `route_prefetch_pending`,
        /// `execute_writes`, also `handle` and `render` for sidecar ops)
        /// imply the sidecar fields are populated; pair assertions at use
        /// sites verify.
        ///
        /// The buffers live apart from it (`Buffers`), and the slot holds
        /// their addresses, the same for the server's life. What lies in
        /// them is kept as offset and length integers, never as slices:
        /// the accessors below compute a slice on demand, and assert
        /// that it lies in what this answer wrote.
        pub const Slot = struct {
            request_id: u64 = 0,
            sequence: u32 = 0,
            operation: App.Operation = .root,
            is_mutation: bool = false,

            /// The handle_render CALL in flight carried the request's
            /// method and path for the sidecar to run the handler's
            /// `route` on. Only then may its RESULT be `route_declined`
            /// or `rerouted`.
            route_requested: bool = false,

            /// A submitted operation: the log op of the dispatch whose
            /// end this slot runs the operation for. 0: not one.
            /// `commit_execute_writes` writes its terminal entry
            /// (`wal.EntryFlags.completion` or `completion_failure`) and
            /// resolves the dispatch.
            worker_completes_op: u64 = 0,
            /// With `worker_completes_op`: which of that entry's
            /// dispatches (`worker_completes`).
            worker_completes_index: u8 = 0,
            /// A submitted operation whose writes committed, and with
            /// them its dispatch's terminal entry: a reset after it ends
            /// nothing (`pipeline_reset`).
            worker_committed: bool = false,
            /// A submitted operation that is the worker's failure
            /// operation (its terminal entry is `completion_failure`),
            /// not the one the run named.
            worker_failure: bool = false,
            /// A submitted operation: which of the dispatch's
            /// submissions by this server this is, counted from 1
            /// (`PendingDispatch.submissions`): its attempt in a
            /// failure record. An operation lost is sent again, and a
            /// named one that does not commit is followed by the
            /// failure operation.
            worker_attempt: u32 = 0,

            /// The ticks from the slot's last CALL being sent to its
            /// answer arriving (`Failures.call_answered`), or to the
            /// time limit cutting it off (`Failures.time_limit_pass`):
            /// how long a record says the CALL took
            /// (`failure_record.Duration`). Null while it waits, and
            /// again when the next CALL is sent (`Failures.call_sent`).
            call_ticks: ?u32 = null,

            /// A two-trip prefetch's declarations, as its route result
            /// carried them after the body: checked whole when the
            /// RESULT was read (`declarations_check`), kept here while
            /// the request may wait for the mutation turn, and run from
            /// here (`commit_execute_route_prefetch`). Of
            /// `protocol.declarations_max` bytes, which says why. The
            /// slot's own, for life, in `Buffers`: set once
            /// (`PipelineSlot.init`), and never written whole, only
            /// `declarations_len` bytes from its start.
            declarations_buf: *[@import("protocol.zig").declarations_max]u8,
            declarations_len: u32 = 0,
            /// The handle answer, as its RESULT carried it: copied
            /// whole (`handle_len` bytes) and parsed in place, so the
            /// writes, the dispatches and the page are slices of it
            /// (the offsets below). Of `handle_answer_max` bytes: every
            /// RESULT a bus delivers fits, and nothing is cut. The
            /// four parts share it with no fixed shares: one answer
            /// may be nearly all page, another nearly all writes. The
            /// slot's own, for life, in `Buffers`: set once
            /// (`PipelineSlot.init`), and never written whole.
            handle_buf: *[handle_answer_max]u8,
            handle_len: u32 = 0,

            /// The operation answers a GET: a request's, or a live
            /// page rendered again. Set by the server before the answer
            /// is read (`get_refusal`).
            asked_by_get: bool = false,
            /// Parsed handle-result scalars.
            handle_status: App.Status = .ok,
            /// The handle's session change: sign in (with the user id
            /// the answer carried) or out, or none. Written into the
            /// response's cookie after the commit (`commit_render_sidecar`).
            handle_session: App.SessionChange = .none,
            /// The handle said a refusal's writes and dispatches are
            /// kept (`keep: true`; protocol 17). Never with `ok`.
            handle_keep: bool = false,
            /// The answer was refused because it refuses, writes or
            /// dispatches and does not keep them: the cause its record
            /// gives (`Failures.refused_cause`).
            handle_refused_unkept: bool = false,
            handle_write_count: u8 = 0,
            /// Where the rows each write expects begin: `write_count`
            /// of `protocol.rows_expectation_size`, before the writes.
            handle_rows_offset: u32 = 0,
            handle_dispatch_count: u8 = 0,
            /// The items of the render's list (protocol 19), at most
            /// `protocol.items_max`; 0 for a render that was not run.
            handle_item_count: u8 = 0,
            /// How many of them are not html items (js, signals, a
            /// placement or a removal), which only the browser engine's
            /// answers carry (`items_undeliverable`).
            handle_item_scripts: u8 = 0,
            /// How many of them are placements or removals (protocol 23),
            /// which only a call's answer and a stream's event carry
            /// (`items_unplaceable`).
            handle_item_placed: u8 = 0,
            /// The answer is the browser engine's (`server_answers.zig`):
            /// its list is kept whole, each item apart, never joined, and
            /// a js or signals item is delivered. Set by the server before
            /// the answer is read; false for a navigation's document that
            /// does not use the engine, whose html items are joined into
            /// one page.
            items_kept: bool = false,
            /// The answer is one event of the engine's, a call's or a
            /// stream's, which applies a placement or a removal; not a
            /// navigation's document, which is the page whole. Set with
            /// `items_kept`, and only beside it.
            items_placeable: bool = false,
            /// Where the list lies in `handle_buf`, from its count to its
            /// last byte, when it is kept (`items`).
            items_offset: u32 = 0,
            items_len: u32 = 0,
            /// The checksum of the list as the sidecar encoded it, from
            /// its count to its last byte: what a stream compares to
            /// tell an unchanged page (`stream_page` in `server_stream_renders.zig`),
            /// taken before the html items are joined in place.
            handle_items_checksum: u128 = 0,
            /// The list holds a js or signals item, and the answer is not
            /// the engine's, which alone can deliver one: the answer was
            /// refused, its cause `items_undeliverable`
            /// (`Failures.refused_cause`).
            handle_items_undeliverable: bool = false,
            /// The list holds a placement or a removal, and the answer is
            /// a navigation's document of the engine: the answer was
            /// refused, its cause `items_unplaceable`.
            handle_items_unplaceable: bool = false,
            /// Why the answer was refused, when the cause is the
            /// handle's and has a text of its own (`refusal_told`):
            /// what its record says (`Failures.refused`).
            refusal_cause: ?FailureCause = null,
            refusal_text_buf: [refusal_text_max]u8 = undefined,
            refusal_text_len: u16 = 0,
            body_len: u16 = 0,

            /// Slice-via-offset fields. Compute slice on demand against
            /// the stable buffer — never store slice values in the
            /// struct (would invalidate on any struct copy). 32 bits:
            /// `handle_answer_max` is past 16.
            handle_writes_offset: u32 = 0,
            handle_writes_len: u32 = 0,
            handle_dispatches_offset: u32 = 0,
            handle_dispatches_len: u32 = 0,
            /// The page: the list's html items joined in order, in place
            /// over the list (`items_read`), so a slice of `handle_buf`
            /// as the page was before protocol 19.
            html_offset: u32 = 0,
            html_len: u32 = 0,

            /// The slot's two buffers, apart from it: a slot is reset
            /// whole for every request, and these are not written then.
            /// One for each slot, on the heap for the server's life
            /// (`PipelineSlot.Memory`).
            pub const Buffers = struct {
                declarations: [@import("protocol.zig").declarations_max]u8,
                handle: [handle_answer_max]u8,
            };

            comptime {
                assert(handle_answer_max <= std.math.maxInt(u32));
                // A slot is written whole when it is let go. A buffer
                // belongs in `Buffers`.
                for (@typeInfo(Slot).@"struct".fields) |field| {
                    assert(@sizeOf(field.type) <= slot_field_size_max);
                }
            }

            pub fn refusal_text(self: *const Slot) []const u8 {
                assert((self.refusal_cause != null) == (self.refusal_text_len > 0));
                return self.refusal_text_buf[0..self.refusal_text_len];
            }

            pub fn handle_rows(self: *const Slot) []const u8 {
                const size = @import("protocol.zig").rows_expectation_size;
                const len = @as(u32, self.handle_write_count) * size;
                assert(self.handle_rows_offset + len <= self.handle_len);
                return self.handle_buf[self.handle_rows_offset..][0..len];
            }
            pub fn handle_writes(self: *const Slot) []const u8 {
                assert(self.handle_writes_offset + self.handle_writes_len <= self.handle_len);
                return self.handle_buf[self.handle_writes_offset..][0..self.handle_writes_len];
            }
            pub fn handle_dispatches(self: *const Slot) []const u8 {
                const off = self.handle_dispatches_offset;
                assert(off + self.handle_dispatches_len <= self.handle_len);
                return self.handle_buf[off..][0..self.handle_dispatches_len];
            }
            pub fn html(self: *const Slot) []const u8 {
                assert(!self.items_kept);
                assert(self.html_offset + self.html_len <= self.handle_len);
                return self.handle_buf[self.html_offset..][0..self.html_len];
            }
            /// The list as the sidecar encoded it, kept whole
            /// (`items_kept`): `kissly.items_of` reads it.
            pub fn items(self: *const Slot) []const u8 {
                assert(self.items_kept);
                assert(self.items_len >= 1);
                assert(self.items_offset + self.items_len == self.handle_len);
                return self.handle_buf[self.items_offset..][0..self.items_len];
            }
        };

        /// What a reader says of an answer it refuses. The server maps
        /// it to what the request's client is told.
        pub const Refusal = enum { violation, failed };

        /// One query declaration of a two-trip prefetch, read from the
        /// sidecar's RESULT. Slices into the slot's `declarations_buf`.
        pub const PrefetchDeclaration = struct {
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
        pub fn parse_prefetch_declaration(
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
        fn declarations_check(
            op: App.Operation,
            data: []const u8,
            reference: u128,
            comptime call_name: []const u8,
        ) bool {
            const proto = @import("protocol.zig");
            if (data.len > proto.declarations_max) {
                log.mark.warn("ref={x:0>32}: " ++
                    call_name ++ ": declarations of .{s} are {d} bytes, limit {d}", .{
                    reference,
                    @tagName(op),
                    data.len,
                    proto.declarations_max,
                });
                return false;
            }
            if (data.len == 0) {
                log.mark.warn("ref={x:0>32}: " ++
                    call_name ++ ": .{s} has no query count", .{ reference, @tagName(op) });
                return false;
            }
            const query_count = data[0];
            if (query_count > proto.queries_max) {
                log.mark.warn("ref={x:0>32}: " ++
                    call_name ++ ": .{s} declares {d} queries, limit {d}", .{
                    reference,
                    @tagName(op),
                    query_count,
                    proto.queries_max,
                });
                return false;
            }
            var modes: [proto.queries_max]proto.QueryMode = undefined;
            var pos: usize = 1;
            for (modes[0..query_count], 0..) |*mode, index| {
                const at = pos;
                const declaration = parse_prefetch_declaration(data, &pos) catch |err| {
                    switch (err) {
                        error.Malformed => log.mark.warn("ref={x:0>32}: " ++
                            call_name ++ ": .{s} query {d}: " ++
                            "declaration malformed at byte {d} of {d}", .{
                            reference,
                            @tagName(op),
                            index + 1,
                            at,
                            data.len,
                        }),
                        error.SqlEmpty => log.mark.warn("ref={x:0>32}: " ++
                            call_name ++ ": .{s} query {d}: " ++
                            "has no SQL", .{ reference, @tagName(op), index + 1 }),
                        // A declaration's SQL length is after its mode.
                        error.SqlTooLong => log.mark.warn("ref={x:0>32}: " ++
                            call_name ++ ": .{s} query {d}: " ++
                            "SQL of {d} bytes, limit {d}", .{
                            reference,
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
            return declarations_keys_check(
                op,
                data,
                pos,
                modes[0..query_count],
                reference,
                call_name,
            );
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
            reference: u128,
            comptime call_name: []const u8,
        ) bool {
            assert(start <= data.len);
            assert(modes.len <= @import("protocol.zig").queries_max);
            if (start == data.len or data[start] != modes.len) {
                log.mark.warn("ref={x:0>32}: " ++
                    call_name ++ ": .{s} names {d} keys for {d} queries", .{
                    reference,
                    @tagName(op),
                    if (start == data.len) 0 else data[start],
                    modes.len,
                });
                return false;
            }
            var pos = start + 1;
            for (modes, 0..) |mode, index| {
                const key_len: usize = if (pos < data.len) data[pos] else 0;
                if (pos + 1 + key_len + 1 > data.len) {
                    log.mark.warn("ref={x:0>32}: " ++
                        call_name ++ ": .{s} key {d}: keys cut short at byte " ++
                        "{d} of {d}", .{ reference, @tagName(op), index + 1, pos, data.len });
                    return false;
                }
                pos += 1 + key_len;
                if (data[pos] != @intFromEnum(mode)) {
                    log.mark.warn("ref={x:0>32}: " ++
                        call_name ++ ": .{s} key {d}: mode {d}, its query's {d}", .{
                        reference,
                        @tagName(op),
                        index + 1,
                        data[pos],
                        @intFromEnum(mode),
                    });
                    return false;
                }
                pos += 1;
            }
            assert(pos <= data.len);
            if (pos != data.len) {
                log.mark.warn("ref={x:0>32}: " ++ call_name ++
                    ": .{s}: {d} bytes after the keys", .{
                    reference,
                    @tagName(op),
                    data.len - pos,
                });
                return false;
            }
            return true;
        }

        /// Read a handle answer into the slot: copied whole into
        /// `handle_buf`, then its header, writes, dispatches and the
        /// render's list (`items_read`), whose html items are joined
        /// into the page.
        /// Null when it is read; otherwise, with a warning, why it is
        /// refused. Nothing of a refused answer is applied.
        /// `reference` is the operation's, for the log (`failure_record.zig`).
        pub fn parse_handle_answer(slot: *Slot, data: []const u8, reference: u128) ?Refusal {
            assert(reference != 0);
            // Pair: a bus delivers at most `frame_max` bytes of RESULT
            // (`handle_answer_max` asserts it at comptime).
            assert(data.len <= handle_answer_max);

            // Copied whole, once, then read only from the copy, which
            // is rewritten in place (`items_read` joins the html items
            // over the list). `data` is the bus's own copy and is kept as
            // delivered: the failure record reads it (`shm_bus.frames`).
            stdx.copy_disjoint(.exact, u8, slot.handle_buf[0..data.len], data);
            slot.handle_len = @intCast(data.len);
            const answer = slot.handle_buf[0..data.len];

            const header = parse_combined_header_into_slot(slot, answer, reference);
            const header_end = header catch |err| {
                switch (err) {
                    error.Short => log.mark.warn("ref={x:0>32}: " ++
                        "sidecar: handle RESULT refused: {d} bytes " ++
                        "do not hold a status, session and write count", .{ reference, data.len }),
                    // Logged where it was read.
                    error.Session, error.Keep => {},
                }
                return .violation;
            };
            const writes = parse_writes_section_into_slot(slot, answer, header_end, reference);
            const writes_end = writes orelse
                return .violation;
            const dispatches = parse_dispatches_section_into_slot(
                slot,
                answer,
                writes_end,
                reference,
            );
            const dispatches_end = dispatches catch |err| return switch (err) {
                error.Violation => .violation,
                error.NoSuchWorker => .failed,
            };
            assert(dispatches_end <= answer.len);
            if (!items_read(slot, answer, dispatches_end, reference)) return .violation;
            // Said now, the answer read whole: one that breaks the
            // protocol is refused for that first.
            if (slot.refusal_cause != null) {
                assert(slot.refusal_cause.? == .status_unknown);
                refusal_log(slot, reference);
                return .failed;
            }

            if (get_refusal(slot, reference)) |refusal| return refusal;

            // A read operation took no write lock, opened no transaction
            // and gets no WAL entry. Writes or dispatches from one would
            // be applied outside all three, so the RESULT is refused.
            // Not a violation: the SDK does not know which operations
            // write, and does not refuse it at the call.
            if (!slot.is_mutation) {
                const write_count = slot.handle_write_count;
                const dispatch_count = slot.handle_dispatch_count;
                const revokes = slot.handle_session.revokes() != null;
                if (write_count > 0 or dispatch_count > 0 or revokes) {
                    log.mark.warn("ref={x:0>32}: " ++
                        "sidecar: read action .{s} returned {d} writes, " ++
                        "{d} dispatches and {s}. Refused: the action is not marked as " ++
                        "a write. Rebuild the project.", .{
                        reference,
                        @tagName(slot.operation),
                        write_count,
                        dispatch_count,
                        if (revokes) "a revoke" else "no revoke",
                    });
                    return .failed;
                }
            }
            if (refusal_unkept(slot, reference)) |refusal| return refusal;
            if (slot.items_kept) return items_unplaceable(slot, reference);
            return items_undeliverable(slot, reference);
        }

        /// A placement or a removal changes one element of the page the
        /// browser shows; a navigation's document is the page whole, and
        /// the engine applies none of its markup piece by piece. An
        /// answer to one whose list holds one fails, nothing of it
        /// applied, its cause `items_unplaceable`: refused before the
        /// commit, as `items_undeliverable` is. Not a violation: the SDK
        /// encodes what the render wrote, not knowing which a request is.
        fn items_unplaceable(slot: *Slot, reference: u128) ?Refusal {
            assert(slot.items_kept);
            assert(!slot.handle_items_unplaceable);
            assert(!slot.handle_refused_unkept);
            assert(slot.handle_item_placed <= slot.handle_item_scripts);
            if (slot.items_placeable) return null;
            if (slot.handle_item_placed == 0) return null;
            log.mark.warn("ref={x:0>32}: sidecar: .{s} answered {d} placements or removals " ++
                "to a navigation: its document is the page whole, and only a call's answer or " ++
                "a stream's event places or removes. Failed, nothing applied.", .{
                reference,
                @tagName(slot.operation),
                slot.handle_item_placed,
            });
            slot.handle_items_unplaceable = true;
            return .failed;
        }

        /// Only the browser engine's answers carry a js or signals item
        /// (`items_kept`): a document of a page that does not use the
        /// engine carries one page. An answer to one whose list holds a
        /// js or signals item fails, nothing of it applied, its cause
        /// `items_undeliverable`: refused before the commit, because a
        /// write must not commit when its answer cannot be delivered.
        /// Who sends such a request: a form or a link with no script, or
        /// another program, to a write, whose page is no engine's (its
        /// page says it needs its script,
        /// `failure_page.Words.needs_script`). Not a violation: the SDK
        /// encodes what the render returned, not knowing which a request
        /// is.
        fn items_undeliverable(slot: *Slot, reference: u128) ?Refusal {
            assert(!slot.items_kept);
            assert(!slot.handle_items_undeliverable);
            assert(!slot.handle_refused_unkept);
            assert(slot.handle_item_scripts <= slot.handle_item_count);
            if (slot.handle_item_scripts == 0) return null;
            log.mark.warn("ref={x:0>32}: sidecar: .{s} answered {d} js or signals items to a " ++
                "request the page's script (the engine) did not send: only its call can carry " ++
                "them. Failed, nothing applied. To serve such a request, return markup alone " ++
                "when ctx.dispatch is null.", .{
                reference,
                @tagName(slot.operation),
                slot.handle_item_scripts,
            });
            slot.handle_items_undeliverable = true;
            return .failed;
        }

        /// The render's list, from `start`: `[item_count]` then per item
        /// `[kind][len: u32 BE][bytes]`, nothing after the last. Each
        /// item checked (`item_check`); false, with a warning, when the
        /// list is refused, a violation, as no correct SDK sends it.
        /// When it is read: its checksum taken, and, unless it is kept
        /// (`items_kept`: `items_offset`, `items_len`), its html items
        /// joined in order over it, in place, as the page
        /// (`html_offset`, `html_len`).
        fn items_read(slot: *Slot, answer: []u8, start: u32, reference: u128) bool {
            const proto = @import("protocol.zig");
            assert(start <= answer.len);
            const operation = @tagName(slot.operation);
            if (start == answer.len) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the answer of .{s} " ++
                    "ends before its item count", .{ reference, operation });
                return false;
            }
            const count = answer[start];
            if (count > proto.items_max) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} returned {d} " ++
                    "items, the limit is {d}", .{ reference, operation, count, proto.items_max });
                return false;
            }
            var pos: u32 = start + 1;
            var scripts: u8 = 0;
            var placed: u8 = 0;
            // The page: the markup of the html items and the placements
            // together, held to the SDK's
            // `page_max` here, as the SDK holds it at the render
            // (`answer.ts`, `itemsEncode`), whatever form the request is
            // answered in. Within it, what the form does not fit is the
            // render's failure, decided by the server.
            const page_max = @import("http_response.zig").answer_page_max;
            var page_len: u64 = 0;
            for (0..count) |index| {
                if (answer.len - pos < proto.item_header_size) {
                    log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} of " ++
                        "{d} from .{s} is cut short", .{ reference, index + 1, count, operation });
                    return false;
                }
                const kind = std.meta.intToEnum(proto.ItemKind, answer[pos]) catch {
                    log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} of " ++
                        "{d} from .{s} is of kind {d}", .{
                        reference, index + 1, count, operation, answer[pos],
                    });
                    return false;
                };
                const len = std.mem.readInt(u32, answer[pos + 1 ..][0..4], .big);
                pos += proto.item_header_size;
                if (answer.len - pos < len) {
                    log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} of " ++
                        "{d} from .{s} is cut short", .{ reference, index + 1, count, operation });
                    return false;
                }
                if (!item_check(kind, answer[pos..][0..len], reference, operation, index)) {
                    return false;
                }
                if (kind != .html) scripts += 1;
                if (kind.targets()) placed += 1;
                if (kind == .html) page_len += len;
                if (kind.places()) {
                    // Past its selector and line feed (`item_check`).
                    const selector_len = std.mem.indexOfScalar(u8, answer[pos..][0..len], '\n').?;
                    page_len += len - selector_len - 1;
                }
                if (page_len > page_max) {
                    log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the page of " ++
                        ".{s} is {d} bytes, the limit is {d} (the SDK's page_max)", .{
                        reference, operation, page_len, page_max,
                    });
                    return false;
                }
                pos += len;
            }
            assert(page_len <= page_max);
            assert(pos <= answer.len);
            if (pos != answer.len) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: {d} bytes after " ++
                    "the items of .{s}", .{ reference, answer.len - pos, operation });
                return false;
            }
            assert(scripts <= count);
            assert(placed <= scripts);
            slot.handle_item_count = count;
            slot.handle_item_scripts = scripts;
            slot.handle_item_placed = placed;
            slot.handle_items_checksum = checksum(answer[start..]);
            slot.html_offset = start;
            slot.html_len = 0;
            if (slot.items_kept) {
                slot.items_offset = start;
                slot.items_len = @intCast(answer.len - start);
                return true;
            }
            // A list with an item that is not html is refused
            // (`items_undeliverable`): it has no page to join.
            if (scripts == 0) items_join(slot, answer, start);
            return true;
        }

        /// The html items of a checked list of html items alone, joined
        /// in order at the list's start, over its count and headers:
        /// each moves toward the start, never past bytes not yet moved,
        /// so the copy is forwards.
        fn items_join(slot: *Slot, answer: []u8, start: u32) void {
            const proto = @import("protocol.zig");
            assert(slot.handle_item_scripts == 0);
            var source: u32 = start + 1;
            var target: u32 = start;
            for (0..slot.handle_item_count) |_| {
                assert(answer[source] == @intFromEnum(proto.ItemKind.html));
                const len = std.mem.readInt(u32, answer[source + 1 ..][0..4], .big);
                source += proto.item_header_size;
                assert(target < source);
                stdx.copy_left(.exact, u8, answer[target..][0..len], answer[source..][0..len]);
                target += len;
                source += len;
            }
            assert(source == answer.len);
            assert(target <= source);
            slot.html_offset = start;
            slot.html_len = target - start;
        }

        /// One item of a render's list: valid UTF-8; markup with no
        /// control byte but TAB, LF and CR; a js or signals item with
        /// no control byte at all and no `<`, valid JSON of its shape
        /// (`json_validate.zig`); a placement's or a removal's selector
        /// 1 to `selector_max` bytes with no control byte, a
        /// placement's ended by a line feed and followed by its markup
        /// (`selector_length`). False, with a warning, when not.
        fn item_check(
            kind: @import("protocol.zig").ItemKind,
            bytes: []const u8,
            reference: u128,
            operation: []const u8,
            index: usize,
        ) bool {
            const json_validate = @import("json_validate.zig");
            if (!std.unicode.utf8ValidateSlice(bytes)) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} " ++
                    "({s}) from .{s} is not valid UTF-8", .{
                    reference, index + 1, @tagName(kind), operation,
                });
                return false;
            }
            // Where the markup of a placement begins, past its selector
            // and line feed; a removal is its selector alone.
            const start: usize = if (kind.targets()) start: {
                const selector_len =
                    selector_length(kind, bytes, reference, operation, index) orelse return false;
                break :start if (kind.places()) selector_len + 1 else bytes.len;
            } else 0;
            assert(start <= bytes.len);
            for (bytes[start..], start..) |byte, at| {
                const control = byte < 0x20 or byte == 0x7f;
                const allowed = switch (kind) {
                    .html, .append, .prepend, .before, .after => !control or
                        byte == '\t' or byte == '\n' or byte == '\r',
                    .js, .signals => !control and byte != '<',
                    .remove => unreachable,
                };
                if (allowed) continue;
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} " ++
                    "({s}) from .{s} holds byte 0x{x:0>2} at {d}", .{
                    reference, index + 1, @tagName(kind), operation, byte, at,
                });
                return false;
            }
            const shape: json_validate.Shape = switch (kind) {
                .html, .append, .prepend, .before, .after, .remove => return true,
                .js => .js,
                .signals => .signals,
            };
            const refusal = json_validate.validate(bytes, shape) orelse return true;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} ({s}) " ++
                "from .{s} is not JSON of its shape: {s} at byte {d}", .{
                reference,
                index + 1,
                @tagName(kind),
                operation,
                @tagName(refusal.reason),
                refusal.offset,
            });
            return false;
        }

        /// The bytes of the selector of a placement or a removal: up to
        /// the first control byte, which is a placement's line feed and
        /// a removal's none; 1 to `selector_max` of them. Null, with a
        /// warning, when not. What the selector says is the browser's to
        /// read (`packages/client/src/engine.js`); the build checks a
        /// literal one (`client_selector.zig`).
        fn selector_length(
            kind: @import("protocol.zig").ItemKind,
            bytes: []const u8,
            reference: u128,
            operation: []const u8,
            index: usize,
        ) ?usize {
            const proto = @import("protocol.zig");
            assert(kind.targets());
            var len: usize = 0;
            while (len < bytes.len and bytes[len] >= 0x20 and bytes[len] != 0x7f) len += 1;
            const ended = if (kind.places())
                len < bytes.len and bytes[len] == '\n'
            else
                len == bytes.len;
            const unended = if (kind.places())
                "its selector is not ended by a line feed"
            else
                "its selector holds a control byte";
            const why: ?[]const u8 = if (!ended)
                unended
            else if (len == 0)
                "its selector is empty"
            else if (len > proto.selector_max)
                "its selector is over selector_max"
            else
                null;
            if (why) |words| {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: item {d} ({s}) " ++
                    "from .{s}: {s}", .{ reference, index + 1, @tagName(kind), operation, words });
                return null;
            }
            assert(len >= 1);
            assert(len <= proto.selector_max);
            return len;
        }

        /// A GET only reads. The build refuses a GET's handle that
        /// writes, dispatches or changes the session, where it can read
        /// that it does (`get_writes`); this refuses the answer that did
        /// all the same, nothing of it applied, whatever its status.
        fn get_refusal(slot: *Slot, reference: u128) ?Refusal {
            if (!slot.asked_by_get) return null;
            const reads = slot.handle_write_count == 0 and slot.handle_dispatch_count == 0 and
                slot.handle_session == .none;
            if (reads) return null;
            refusal_told(slot, .get_writes, "a GET only reads, and this one answered " ++
                "{d} write(s), {d} dispatch(es) and {s} (match POST)", .{
                slot.handle_write_count,
                slot.handle_dispatch_count,
                switch (slot.handle_session) {
                    .none => "no session change",
                    .sign_in => "a sign-in",
                    .sign_out => "a sign-out",
                    .revoke => "a revoke",
                    .revoke_sign_in => "a revoke and a sign-in",
                },
            });
            refusal_log(slot, reference);
            return .failed;
        }

        /// The answer is refused for `cause`, the handle's, which
        /// `format` tells: kept for its record, after
        /// `[handle] .<operation>: `. A text too long is cut.
        fn refusal_told(
            slot: *Slot,
            cause: FailureCause,
            comptime format: []const u8,
            args: anytype,
        ) void {
            assert(slot.refusal_cause == null);
            assert(slot.refusal_text_len == 0);
            var stream = std.io.fixedBufferStream(&slot.refusal_text_buf);
            const w = stream.writer();
            // A full buffer cuts the text: the rest is not written.
            w.print("[handle] .{s}: ", .{@tagName(slot.operation)}) catch {};
            w.print(format, args) catch {};
            slot.refusal_cause = cause;
            slot.refusal_text_len = @intCast(stream.pos);
            assert(slot.refusal_text_len > 0);
        }

        fn refusal_log(slot: *const Slot, reference: u128) void {
            log.mark.warn("ref={x:0>32}: sidecar: answer failed, nothing applied: {s}", .{
                reference,
                slot.refusal_text(),
            });
        }

        /// The status an answer names. One the build did not read in the
        /// operation's handle (`App.operation_statuses`) is refused when
        /// the answer has been read whole (`parse_handle_answer`): the
        /// build refuses a return it cannot read (`status_not_literal`),
        /// so it comes of a handle that got past the build, and its
        /// render was not written for it. The sidecar holds a handle to
        /// the same list and does not render (`dispatch.ts`); this is
        /// the check from the other side.
        fn status_read(slot: *Slot, name: []const u8) App.Status {
            assert(slot.refusal_cause == null);
            const statuses = App.operation_statuses[@intFromEnum(slot.operation)];
            if (App.Status.from_string(name)) |status| {
                if (std.mem.indexOfScalar(App.Status, statuses, status) != null) return status;
            }
            // What a sidecar named may be any bytes: a line of the log
            // is one line.
            var shown_buf: [status_shown_max]u8 = undefined;
            const shown = shown_buf[0..@min(name.len, status_shown_max)];
            for (shown, name[0..shown.len]) |*to, from| {
                to.* = if (std.ascii.isPrint(from)) from else '?';
            }
            refusal_told(slot, .status_unknown, "returned the status \"{s}\", which is not one " ++
                "the build read in it", .{shown});
            // Of no use: the answer is refused (`refusal_cause`).
            return .ok;
        }

        /// A status that is not `ok` is a refusal, and a refusal changes
        /// nothing: an answer that refuses with writes or dispatches it
        /// does not keep (`keep: true`) fails, none of them applied.
        /// The build refuses the handle that can answer it
        /// (`write_before_refusal`); this is the check behind it, for a
        /// handle the build could not read the same way. Not a
        /// violation: the SDK sends what the handle returned.
        fn refusal_unkept(slot: *Slot, reference: u128) ?Refusal {
            assert(!slot.handle_refused_unkept);
            if (slot.handle_keep) assert(slot.handle_status != .ok);
            if (slot.handle_status == .ok or slot.handle_keep) return null;
            const write_count = slot.handle_write_count;
            const dispatch_count = slot.handle_dispatch_count;
            if (write_count == 0 and dispatch_count == 0) return null;
            log.mark.warn("ref={x:0>32}: sidecar: .{s} refused with {s} after {d} writes and " ++
                "{d} dispatches, and does not keep them. Failed: a refusal changes nothing; " ++
                "return `keep: true` beside the status to keep them.", .{
                reference,
                @tagName(slot.operation),
                @tagName(slot.handle_status),
                write_count,
                dispatch_count,
            });
            slot.handle_refused_unkept = true;
            return .failed;
        }

        /// Parse the fixed-prefix header of a combined RESULT into the
        /// slot: status, session, write count. Returns the byte offset
        /// past the header. `error.Short` when the frame is cut short;
        /// `error.Session` (logged here) when its session part is not
        /// one a handle may answer; `error.Keep` (logged here) when its
        /// keep byte is neither 0 nor 1, or keeps the writes of `ok`.
        fn parse_combined_header_into_slot(
            slot: *Slot,
            data: []const u8,
            reference: u128,
        ) error{ Short, Session, Keep }!u32 {
            const protocol = @import("protocol.zig");
            if (data.len < protocol.handle_result_min_size) return error.Short;

            var pos: u32 = 0;
            const status_len = std.mem.readInt(u16, data[pos..][0..2], .big);
            pos += 2;
            // +4 for session, keep, write_count, dispatch_count.
            if (pos + status_len + 4 > data.len) return error.Short;
            assert(pos + status_len <= data.len);

            const status_slice = data[pos..][0..status_len];
            slot.handle_status = status_read(slot, status_slice);
            pos += status_len;

            pos = try parse_session_into_slot(slot, data, pos, reference);

            // The keep byte, the write count, then (read by the
            // dispatches section) the dispatch count.
            if (pos + 3 > data.len) return error.Short;
            // Of a status that was refused, the keep byte says nothing:
            // the status is not the `ok` that stands in for it.
            const ok = slot.handle_status == .ok and slot.refusal_cause == null;
            if (data[pos] > 1 or (data[pos] == 1 and ok)) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} answered " ++
                    "keep byte {d} with status {s}", .{
                    reference,
                    @tagName(slot.operation),
                    data[pos],
                    @tagName(slot.handle_status),
                });
                return error.Keep;
            }
            slot.handle_keep = data[pos] == 1;
            pos += 1;
            slot.handle_write_count = data[pos];
            pos += 1;
            assert(pos <= data.len);
            return pos;
        }

        /// The session part of a handle answer at `pos`: one byte, and
        /// the user id after it when it names one
        /// (`protocol.SessionByte`). Refused: a byte that is none of
        /// them, an id of zero, and any change but a plain revoke from a
        /// submitted operation or a cron's run, which have no browser.
        /// A revoke from a read operation is refused with its writes
        /// (`parse_handle_answer`).
        fn parse_session_into_slot(
            slot: *Slot,
            data: []const u8,
            start: u32,
            reference: u128,
        ) error{ Short, Session }!u32 {
            const protocol = @import("protocol.zig");
            assert(start < data.len);
            var pos = start;
            const session_byte = std.meta.intToEnum(protocol.SessionByte, data[pos]) catch {
                log.mark.warn("ref={x:0>32}: " ++
                    "sidecar: handle RESULT refused: .{s} answered session " ++
                    "byte {d}", .{ reference, @tagName(slot.operation), data[pos] });
                return error.Session;
            };
            pos += 1;
            var user: u128 = 0;
            if (session_byte.names_user()) {
                if (pos + protocol.session_user_size > data.len) return error.Short;
                user = std.mem.readInt(u128, data[pos..][0..protocol.session_user_size], .little);
                pos += protocol.session_user_size;
                if (user == 0) {
                    log.mark.warn("ref={x:0>32}: " ++
                        "sidecar: handle RESULT refused: .{s} names user zero " ++
                        "in its session change", .{ reference, @tagName(slot.operation) });
                    return error.Session;
                }
            }
            slot.handle_session = switch (session_byte) {
                .none => .none,
                .sign_out => .sign_out,
                .sign_in => .{ .sign_in = user },
                .revoke => .{ .revoke = user },
                .revoke_sign_in => .{ .revoke_sign_in = user },
            };
            if (slot.handle_session.changes_browser()) {
                const no_browser = slot.worker_completes_op != 0 or App.is_cron(slot.operation);
                if (no_browser) {
                    log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} changes a " ++
                        "session, and has no browser (submitted by a worker, or a cron)", .{
                        reference,
                        @tagName(slot.operation),
                    });
                    return error.Session;
                }
            }
            return pos;
        }

        /// Check the writes section of an answer, from `start`, and
        /// record where it is. Returns the offset past it, or null
        /// (with a warning) when the answer is refused: more writes
        /// than `protocol.writes_max`, or a write that is cut short or
        /// whose SQL is empty or over `protocol.sql_max`. A refused
        /// write is never partly applied: nothing of the answer is.
        fn parse_writes_section_into_slot(
            slot: *Slot,
            answer: []const u8,
            start: u32,
            reference: u128,
        ) ?u32 {
            const protocol = @import("protocol.zig");
            assert(start <= answer.len);
            const count = slot.handle_write_count;
            const operation = slot.operation;
            if (count > protocol.writes_max) {
                log.mark.warn("ref={x:0>32}: " ++
                    "sidecar: handle RESULT refused: .{s} returned {d} writes, " ++
                    "the limit is {d}", .{
                    reference,
                    @tagName(operation),
                    count,
                    protocol.writes_max,
                });
                return null;
            }

            var pos = rows_section_read(slot, answer, start, reference) orelse return null;
            const writes_start = pos;
            for (0..count) |index| {
                pos = write_end(answer, pos) catch |err| {
                    switch (err) {
                        error.CutShort => log.mark.warn("ref={x:0>32}: " ++
                            "sidecar: handle RESULT refused: " ++
                            "write {d} of {d} from .{s} is cut short", .{
                            reference,
                            index + 1,
                            count,
                            @tagName(operation),
                        }),
                        error.SqlEmpty => log.mark.warn("ref={x:0>32}: " ++
                            "sidecar: handle RESULT refused: " ++
                            "write {d} of {d} from .{s} has no SQL", .{
                            reference,
                            index + 1,
                            count,
                            @tagName(operation),
                        }),
                        error.SqlTooLong => log.mark.warn("ref={x:0>32}: " ++
                            "sidecar: handle RESULT refused: " ++
                            "write {d} of {d} from .{s} has SQL of {d} bytes, the limit is {d}", .{
                            reference,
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
            slot.handle_writes_offset = writes_start;
            slot.handle_writes_len = pos - writes_start;
            return pos;
        }

        /// The rows each write expects (`protocol.RowsKind`), from
        /// `start`: record where they are and return the offset past
        /// them, or null (with a warning) when they are cut short, a
        /// kind is none of them, or a count stands beside a kind that
        /// takes none.
        fn rows_section_read(slot: *Slot, answer: []const u8, start: u32, reference: u128) ?u32 {
            const protocol = @import("protocol.zig");
            const count = slot.handle_write_count;
            assert(count <= protocol.writes_max);
            assert(start <= answer.len);
            const size = @as(u32, count) * protocol.rows_expectation_size;
            if (start + size > answer.len) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the rows of " ++
                    ".{s}'s {d} writes are cut short", .{
                    reference,
                    @tagName(slot.operation),
                    count,
                });
                return null;
            }
            for (0..count) |index| {
                const at = start + index * protocol.rows_expectation_size;
                const kind = std.meta.intToEnum(protocol.RowsKind, answer[at]) catch null;
                const rows = std.mem.readInt(u32, answer[at + 1 ..][0..4], .big);
                const valid = if (kind) |known| known == .exactly or rows == 0 else false;
                if (!valid) {
                    log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: write {d} " ++
                        "of .{s} expects rows of kind {d}, count {d}", .{
                        reference,
                        index + 1,
                        @tagName(slot.operation),
                        answer[at],
                        rows,
                    });
                    return null;
                }
            }
            slot.handle_rows_offset = start;
            return start + size;
        }

        /// Run the writes of a parsed answer on `write_view`, each
        /// held to the rows it expects. False when one failed, SQLite's
        /// refusal or a count of rows other than the one expected
        /// (`storage.write_failure` says which): the caller rolls the
        /// transaction back.
        pub fn writes_execute(write_view: anytype, slot: *const Slot, reference: u128) bool {
            const protocol = @import("protocol.zig");
            assert(reference != 0);
            const data = slot.handle_writes();
            const rows = slot.handle_rows();
            const write_count = slot.handle_write_count;
            // Pair: `parse_writes_section_into_slot` refused an answer
            // over these limits or with a write cut short.
            assert(write_count <= protocol.writes_max);
            assert(data.len <= @import("wal.zig").body_max);
            if (write_count > 0) assert(data.len > 0);
            var dpos: usize = 0;
            for (0..write_count) |index| {
                const sql_len = std.mem.readInt(u16, data[dpos..][0..2], .big);
                dpos += 2;
                assert(sql_len > 0);
                assert(sql_len <= protocol.sql_max);
                const sql = data[dpos..][0..sql_len];
                dpos += sql_len;
                const param_count = data[dpos];
                dpos += 1;
                const params_start = dpos;
                dpos = protocol.skip_params(data, dpos, param_count).?;
                const params = data[params_start..dpos];
                const expectation = rows[index * protocol.rows_expectation_size ..];
                const kind: protocol.RowsKind = @enumFromInt(expectation[0]);
                const expected: ?u32 = switch (kind) {
                    .exactly => std.mem.readInt(u32, expectation[1..5], .big),
                    .unstated, .any => null,
                };
                if (!write_view.execute_raw(sql, params, param_count, expected)) {
                    log.mark.warn("ref={x:0>32}: handler write failed: {s} " ++
                        "(params={d}). The request is rolled back. Check table names, " ++
                        "column types, constraints and the rows the write expects.", .{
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
            slot: *Slot,
            answer: []const u8,
            start: u32,
            reference: u128,
        ) error{ Violation, NoSuchWorker }!u32 {
            assert(start <= answer.len);
            const operation = slot.operation;
            if (start == answer.len) {
                log.mark.warn("ref={x:0>32}: " ++
                    "sidecar: handle RESULT refused: the answer of .{s} ends " ++
                    "before its dispatch count", .{ reference, @tagName(operation) });
                return error.Violation;
            }
            const count = answer[start];
            slot.handle_dispatch_count = count;
            slot.handle_dispatches_offset = start + 1;
            slot.handle_dispatches_len = 0;
            if (count == 0) return start + 1;

            if (count > constants.dispatches_per_handle_max) {
                log.mark.warn("ref={x:0>32}: " ++
                    "sidecar: handle RESULT refused: .{s} dispatches {d} workers, " ++
                    "the limit is {d}", .{
                    reference,
                    @tagName(operation),
                    count,
                    constants.dispatches_per_handle_max,
                });
                return error.Violation;
            }
            // An operation submitted for a dispatch takes its place in
            // the pending index, and has no other (`protocol.zig`).
            if (slot.worker_completes_op != 0 and count > constants.submitted_dispatches_max) {
                log.mark.warn("ref={x:0>32}: " ++
                    "sidecar: handle RESULT refused: .{s}, submitted for a worker's " ++
                    "dispatch, dispatches {d} workers, the limit is {d}", .{
                    reference,
                    @tagName(operation),
                    count,
                    constants.submitted_dispatches_max,
                });
                return error.Violation;
            }

            const pd = @import("pending_dispatch.zig");
            const body = answer[start + 1 ..];
            var dpos: usize = 0;
            for (0..count) |index| {
                const parsed = pd.parse_one_dispatch(body, &dpos) orelse {
                    log.mark.warn("ref={x:0>32}: " ++
                        "sidecar: handle RESULT refused: dispatch {d} of {d} " ++
                        "from .{s} is cut short or over the size limits", .{
                        reference,
                        index + 1,
                        count,
                        @tagName(operation),
                    });
                    return error.Violation;
                };
                // The run time's half of a pair: the build refuses a
                // dispatch whose target is no worker where it can read
                // it (`worker_uses_check`, `annotation_body_checks.zig`);
                // what it cannot read (a module outside the scanned
                // directory, a name built at run time) is refused here,
                // and fails its request as a case the build rules out
                // would (`.failed`). Nothing of it is applied or logged.
                if (pd.worker_operation(App.Operation, parsed.name) == null) {
                    log.mark.warn("ref={x:0>32}: " ++
                        "sidecar: handle RESULT refused: .{s} dispatches '{s}', " ++
                        "which names no worker of this project", .{
                        reference,
                        @tagName(operation),
                        parsed.name,
                    });
                    return error.NoSuchWorker;
                }
                // The body is pasted as it is into the failure
                // operation's (`failure_body_build`): bytes that are not
                // JSON would fail that operation every time it is sent.
                // The SDK writes it with `JSON.stringify`.
                const dispatched = parsed.args[pd.dispatch_args_id_size..];
                if (!@import("json_check.zig").valid(dispatched)) {
                    log.mark.warn("ref={x:0>32}: " ++
                        "sidecar: handle RESULT refused: .{s} dispatches '{s}' with a " ++
                        "body that is not JSON", .{
                        reference,
                        @tagName(operation),
                        parsed.name,
                    });
                    return error.Violation;
                }
            }
            assert(dpos <= body.len);
            slot.handle_dispatches_len = @intCast(dpos);
            return start + 1 + @as(u32, @intCast(dpos));
        }

        /// Read a 2-RT route+prefetch RESULT into the slot. Format:
        ///   [operation:2 BE][id:16 LE][body_len:2 BE][body]
        ///   [query_count:1][queries...][key_count:1][keys...]
        /// Null when it is taken: `message` holds the request's message
        /// and the slot its operation, body_len, is_mutation,
        /// declarations_buf and declarations_len. Otherwise, why it is
        /// refused, with the slot left for the server to cancel: a
        /// violation but for a body over `body_max` (below). `message`
        /// is written in place, and holds nothing to be read when the
        /// result is refused.
        pub fn parse_route_result(
            slot: *Slot,
            data: []const u8,
            message: *App.Message,
            reference: u128,
        ) ?Refusal {
            assert(reference != 0);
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
            // A cron has no request: no route of the SDK's names one
            // (`registryCheck` in dispatch.ts).
            if (App.is_cron(op)) {
                log.mark.warn("ref={x:0>32}: route_prefetch: route result names .{s}, a cron", .{
                    reference,
                    @tagName(op),
                });
                return .violation;
            }
            // A worker is one function, run in a worker process: it has
            // no handle, and no request runs it. The build refuses a
            // route on one, and the SDK a route table that names one
            // (`registryCheck` in dispatch.ts).
            if (op.is_worker()) {
                log.mark.warn("ref={x:0>32}: " ++
                    "route_prefetch: route result names .{s}, a worker's action", .{
                    reference,
                    @tagName(op),
                });
                return .violation;
            }

            slot.operation = op;
            const id = std.mem.readInt(u128, data[pos..][0..16], .little);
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
            if (body_len > App.route_body_max) {
                log.mark.warn(
                    "ref={x:0>32}: " ++
                        "route_prefetch: .{s} route body is {d} bytes, the most is {d} " ++
                        "(body_max)",
                    .{ reference, @tagName(op), body_len, App.route_body_max },
                );
                return .failed;
            }
            message.set_bytes(op, id, data[pos..][0..body_len]);
            if (body_len > 0) slot.body_len = body_len;
            pos += body_len;

            if (!declarations_take(slot, op, data[pos..], reference, "route_prefetch")) {
                return .violation;
            }
            slot.is_mutation = op.is_mutation();
            return null;
        }

        /// A submitted operation's prefetch RESULT (the
        /// `submitted_prefetch` CALL's): its declarations, whole, in
        /// the layout a route result's have after the body. Null when
        /// taken (`declarations_buf`, `declarations_len` set); the
        /// slot's operation, id and body are the server's, set when it
        /// sent the CALL (`Workers.submitted_start`).
        pub fn parse_submitted_prefetch(slot: *Slot, data: []const u8, reference: u128) ?Refusal {
            assert(reference != 0);
            assert(slot.worker_completes_op != 0);
            assert(slot.is_mutation);
            assert(slot.operation != .root);
            if (!declarations_take(slot, slot.operation, data, reference, "submitted_prefetch")) {
                return .violation;
            }
            return null;
        }

        /// The declarations (queries and keys), checked whole before
        /// the operation waits for the mutation turn or runs a query,
        /// and copied into the slot: false, with a warning, when they
        /// are over a limit or are not declarations (refused, not cut).
        fn declarations_take(
            slot: *Slot,
            op: App.Operation,
            declarations: []const u8,
            reference: u128,
            comptime call_name: []const u8,
        ) bool {
            assert(op != .root);
            if (!declarations_check(op, declarations, reference, call_name)) return false;
            const declarations_buf = slot.declarations_buf;
            assert(declarations.len <= declarations_buf.len);
            stdx.copy_disjoint(
                .exact,
                u8,
                declarations_buf[0..declarations.len],
                declarations,
            );
            slot.declarations_len = @intCast(declarations.len);
            return true;
        }
    };
}
