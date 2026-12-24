//! The server's side of a live page's renders: what the pipeline tells
//! the streams' bookkeeping (`server_streams.zig`, `Server.live`) at the
//! points of a stream's render, and what it answers a stream's request.
//! A stream's place is taken at a request's first dispatch
//! (`stream_open`), its render started when its CALL is sent
//! (`stream_render_start`), and its end, with a page or not, sent or
//! told to ask again (`stream_first_render_end`, `stream_rerender_end`,
//! `stream_release`); a stream due again is dispatched from its
//! connection (`stream_rerender_try`). Its own file because `server.zig`
//! is near the blob limit. Functions that take the server
//! (`Server.StreamRenders`), as `server_workers.zig`'s and
//! `server_failures.zig`'s do.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const failure_page = @import("failure_page.zig");
const http = @import("http.zig");
const http_response = @import("http_response.zig");
const marks = @import("marks.zig");
const server_file = @import("server.zig");
const sse = @import("sse.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

const CancelOutcome = server_file.CancelOutcome;

pub fn ServerStreamRendersType(comptime App: type, comptime Server: type) type {
    return struct {
        const PipelineSlot = Server.PipelineSlot;
        const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;
        const Streams = @FieldType(Server, "live").Streams;

        /// At the first dispatch of a request routed to `operation`: a
        /// Datastar GET, or the engine's GET with `Kissly-Stream: 1`
        /// (`docs/plans/client-travel.md`, section 5), over HTTP/1.1 to
        /// a live operation takes a place
        /// before any handler runs (`.stream`), or is refused and
        /// answered (`.refused`): for no place, for its operation's
        /// pause after a time limit, or for a session change its cookie
        /// crossed. Any other request takes none (`.none`) and is
        /// answered once, as any request is: HTTP/1.0 has no chunked
        /// response, and a navigation wants a document.
        pub fn stream_open(
            server: *Server,
            conn: *Connection,
            operation: App.Operation,
        ) enum { none, stream, refused } {
            assert(conn.state == .ready);
            if (!App.is_live(operation)) return .none;
            const request = &conn.request.?;
            switch (request.client) {
                .datastar, .engine_stream => {},
                .navigation, .engine_call => return .none,
            }
            if (request.http_1_0) return .none;
            // A stream's client sends nothing after its request: one that
            // did is no stream's client, and is closed here, unanswered,
            // before a place is taken or a handler runs. The check is
            // whole: nothing more is received while the request waits
            // (`.ready` has no receive in flight), so no stream's answer
            // ever finds bytes behind its request.
            if (conn.recv_pos > conn.request_consumed) {
                log.mark.debug("stream: bytes after its request fd={d}", .{conn.fd});
                server.tracer.count(.streams_refused, 1);
                conn.close_unanswered();
                server.connection_closed(conn);
                return .refused;
            }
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
            stream_retry_respond(server, conn, retry_ms);
            return .refused;
        }

        /// The retry the one answer of the request on `conn` begins
        /// with, when it asked for a stream and cannot be given one
        /// (`http.Request.polls`: the engine's, over HTTP/1.0): what a
        /// refusal now would be told (`Streams.retry_now`), not counted
        /// as one. Null for every other request. Every answer the
        /// engine is written takes it (`sse.encode_headers`), so the
        /// engine, which opens a stream that ended again, comes back as
        /// a slow poll whatever the answer was.
        pub fn poll_retry(server: *Server, conn: *const Connection) ?u32 {
            if (!conn.request.?.polls()) return null;
            const random = server.state_machine.prng.int(u64);
            return server.live.streams.retry_now(server.tick_count, random);
        }

        /// A stream request that took a place and is not given its first
        /// page: its first render failed (the handler threw, the sidecar
        /// was killed or is not there, the time limit passed, the page
        /// does not fit a stream, the answer changed the session), or
        /// its stream was ended (a session change, its lifetime) before
        /// that page was sent. The place, if it still holds one, is
        /// freed here, or by whoever ends its render or its connection
        /// when one is in flight (`place_release_unrendered`); one it
        /// replaces keeps drawing (`live.zig`, `pair_release`).
        ///
        /// An engine's live call (`Kissly-Request` with an order) is a
        /// call: answered with the failure notice of `outcome`, with
        /// `reference` when it held a slot, as any call's, then the
        /// terminating chunk. The engine resolves the call and does not
        /// send it again by itself (`stream_call_failed_respond`).
        ///
        /// Any other (Datastar's, the engine's page stream or its
        /// reopening, order 0) is answered as a refusal is, never with
        /// the failure page: an event appended to a page that is fine,
        /// and a clean end, after which Datastar never asks again, so
        /// that the page would not be live until reloaded. The retry is
        /// the one a refusal now would be told (`Streams.retry_now`), not
        /// counted as a refusal: its own counter.
        pub fn stream_first_render_failed(
            server: *Server,
            conn: *Connection,
            outcome: failure_page.Outcome,
            reference: ?u128,
        ) void {
            assert(conn.state == .ready);
            // A live operation is a read: nothing saved and not shown.
            assert(outcome != .saved_not_shown);
            server.tracer.count(.streams_first_render_failed, 1);
            server.live.place_release_unrendered(server.connections, conn, server.tick_count);
            switch (conn.request.?.client) {
                .engine_stream => |engine| if (engine.order != 0) {
                    stream_call_failed_respond(server, conn, outcome, reference);
                    return;
                },
                .datastar => {},
                .navigation, .engine_call => unreachable,
            }
            const random = server.state_machine.prng.int(u64);
            const retry_ms = server.live.streams.retry_now(server.tick_count, random);
            log.mark.debug("stream: first page not given, told to ask again fd={d} retry={d}ms", .{
                conn.fd,
                retry_ms,
            });
            stream_retry_respond(server, conn, retry_ms);
        }

        comptime {
            // The notice's event is one chunk of a stream, in the
            // connection's own send buffer with the terminating chunk.
            assert(failure_page.engine_event_size_max <= http_response.engine_stream_event_max);
            assert(sse.stream_event_offset + failure_page.engine_event_size_max +
                sse.stream_chunk_tail.len + sse.stream_end_chunk.len <= http.send_buf_max);
        }

        /// Answer a failed live call of the engine with the failure
        /// notice as one chunk of a stream, then the terminating chunk
        /// (`Connection.stream_call_failed_written`). Its cookie: a new
        /// visitor's, as on any answer; a live operation changes no
        /// session.
        fn stream_call_failed_respond(
            server: *Server,
            conn: *Connection,
            outcome: failure_page.Outcome,
            reference: ?u128,
        ) void {
            assert(conn.state == .ready);
            assert(conn.request.?.client.engine_stream.order != 0);
            log.mark.debug("stream: a live call's first page not given, its notice sent fd={d}", .{
                conn.fd,
            });
            const cookie_header = http_response.format_cookie_header(
                &conn.identity.?,
                .none,
                server.state_machine.secret_key,
            );
            const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
            const event_len = failure_page.write_engine_event(
                conn.send_buf[sse.stream_event_offset..],
                failure_page.Notice.of(outcome),
                App.engine_build,
                reference,
                server.failure_development,
            );
            conn.stream_call_failed_written(event_len, cookie);
            if (conn.state == .ending) {
                server.live.ending_hold(server.connections, conn, server.tick_count);
            }
        }

        /// Answer the ready stream request with a stream's headers and
        /// one `retry` of `retry_ms`, with a new visitor's cookie, and
        /// hold the connection until `ServerStreams.periodic` ends it
        /// (`Connection.stream_refuse`, `constants.live_refusal_hold_ms`).
        pub fn stream_retry_respond(server: *Server, conn: *Connection, retry_ms: u32) void {
            assert(conn.state == .ready);
            assert(retry_ms > 0);
            const cookie_header = http_response.format_cookie_header(
                &conn.identity.?,
                .none,
                server.state_machine.secret_key,
            );
            const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
            const sent = conn.stream_refuse(retry_ms, cookie);
            switch (conn.state) {
                // Sent within the call: its hold begins.
                .refusing => if (sent == .sent) server.stream_sent(conn),
                // The engine's ends cleanly once sent, held until it is.
                .ending => server.live.ending_hold(server.connections, conn, server.tick_count),
                // The engine's, sent whole within the call: ended, and
                // freed when the kernel gives its receive back.
                .closing => assert(conn.stream_client() == .engine),
                .free, .receiving, .ready, .sending, .sending_file, .streaming => unreachable,
            }
        }

        /// Answer a ready request the server could not carry out: the
        /// failure page (`failure_respond`), or, for a request that
        /// holds a stream's place (or held one the server ended), the
        /// retry (`stream_first_render_failed`). A live operation is a
        /// read, so a stream's request never has writes saved and not
        /// shown, nor a session change to set.
        pub fn request_failure_respond(
            server: *Server,
            conn: *Connection,
            outcome: failure_page.Outcome,
            session: App.SessionAction,
            reference: ?u128,
        ) void {
            assert(conn.state == .ready);
            switch (server.live.place_of(server.connections, conn)) {
                .none => server.failure_respond(conn, outcome, .outcome, session, reference),
                .held, .ended => {
                    assert(session == .none);
                    stream_first_render_failed(server, conn, outcome, reference);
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
        pub fn stream_render_start(server: *Server, slot: *PipelineSlot, conn: *Connection) void {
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
                monotonic_ns(server),
                commits,
            );
        }

        /// The slot's render ends without a page. A first render's
        /// stream ends with it: its request is answered once, or its
        /// connection is gone, by whoever released it. A re-render
        /// sends nothing, and its stream is tried again after its
        /// backoff (or is over, if it ended meanwhile).
        pub fn stream_release(server: *Server, slot: *PipelineSlot) void {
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
                        monotonic_ns(server),
                        rendered,
                    );
                    assert(ended == .closed);
                },
                .stream => switch (server.live.rerender_end(
                    server.connections,
                    conn,
                    stream,
                    tick_now,
                    monotonic_ns(server),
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
        pub fn slot_reads_begin(server: *Server, slot: *PipelineSlot) void {
            _ = server.state_machine.storage.tables_read_take();
            if (slot.reads_counter == null) {
                slot.reads_counter = server.state_machine.storage.commits.counter;
            }
        }

        /// After them: what they read is this slot's.
        pub fn slot_reads_end(server: *Server, slot: *PipelineSlot) void {
            // Taken: a one-trip request's queries run before its stage.
            assert(slot.kind != .none);
            assert(slot.reads_counter != null);
            slot.reads |= server.state_machine.storage.tables_read_take();
        }

        /// What a stream's render that ended with a page tells the
        /// streams: the tables its statements read, and the page's
        /// checksum. The counter the stream keeps (taken at
        /// `stream_render_start`) is no later than those reads.
        pub fn stream_page(server: *const Server, slot: *const PipelineSlot) Streams.Rendered {
            assert(slot.stage == .render);
            assert(slot.response_large == null);
            // Pair: `stream_page_refused` refused a session change and a
            // page a stream does not carry.
            assert(slot.sidecar.handle_session == .none);
            // A walk of the page: `stream_page_refused` checked it. The
            // engine's event is checked where it is written.
            if (constants.verify and !slot.sidecar.items_kept) {
                assert(http_response.stream_page_fits(slot.sidecar.html()));
            }
            const entry = &server.live.streams.entries[slot.stream.?];
            assert(entry.rendering);
            assert(entry.counter_dispatched <= slot.reads_counter.?);
            server.tracer.stop(.{ .pipeline_stage = .{
                .stage = .render,
                .slot = server.slot_index(slot),
                .op = @intFromEnum(slot.msg.?.operation),
            } });
            return .{ .page = .{
                .reads = slot.reads,
                .checksum = slot.sidecar.handle_items_checksum,
            } };
        }

        /// A stream's first render ended with a page, accepted: it is
        /// the stream's first event, or, when the stream was ended while
        /// the render ran, the request is told to ask again
        /// (`stream_first_render_failed`).
        pub fn stream_first_render_end(
            server: *Server,
            slot: *PipelineSlot,
            conn: *Connection,
        ) bool {
            assert(slot.kind == .request);
            const page = stream_page(server, slot);
            const stream = slot.stream.?;
            slot.stream = null;
            const ended = server.live.first_render_end(
                server.connections,
                conn,
                stream,
                server.tick_count,
                monotonic_ns(server),
                page,
            );
            // What is sent is written, and the slot let go, before any
            // send starts (`Server.encode_and_respond`).
            const cookie_header = http_response.format_cookie_header(
                &slot.identity.?,
                .none,
                server.state_machine.secret_key,
            );
            const event_len = if (ended == .send) stream_event_write(slot, conn) else 0;
            // Kept before the slot is let go: the request held a slot and
            // made its CALLs under it, and the notice of an engine's call
            // names it, as any call's does.
            const reference = slot.reference;
            assert(reference != 0);
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            switch (ended) {
                .send => {
                    const cookie = if (cookie_header.len > 0) cookie_header.slice() else null;
                    // Its first page goes out now: the stream of its key
                    // it replaces ends.
                    server.live.replaced_end(server.connections, stream, server.tick_count);
                    const sent = conn.stream_open_written(event_len, cookie);
                    if (sent == .sent) server.stream_sent(conn);
                },
                .closed => {
                    server.tracer.count(
                        .{ .requests_by_failure = .{ .outcome = .nothing_applied } },
                        1,
                    );
                    stream_first_render_failed(server, conn, .nothing_applied, reference);
                },
                .unchanged, .failed, .ended => unreachable,
            }
            return false;
        }

        /// The event of the page of `slot`, written at
        /// `sse.stream_event_offset` of its connection's send buffer for
        /// `stream_open_written` or `stream_event_written`: the engine's
        /// `kissly` event, or a Datastar patch event. Its length.
        fn stream_event_write(slot: *const PipelineSlot, conn: *Connection) usize {
            switch (conn.stream_client()) {
                .engine => return Server.Answers.stream_event_write(slot, conn),
                .datastar => {},
            }
            return sse.encode_patch_event(
                conn.send_buf[sse.stream_event_offset..],
                slot.sidecar.html(),
            );
        }

        /// A re-render ended with a page: sent as the stream's next
        /// event, unless it is the page sent last, or the stream ended
        /// while the render ran. Never a failure page.
        pub fn stream_rerender_end(server: *Server, slot: *PipelineSlot, conn: *Connection) bool {
            assert(slot.kind == .stream);
            const page = stream_page(server, slot);
            const stream = slot.stream.?;
            slot.stream = null;
            const ended = server.live.rerender_end(
                server.connections,
                conn,
                stream,
                server.tick_count,
                monotonic_ns(server),
                page,
            );
            const event_len = if (ended == .send) stream_event_write(slot, conn) else 0;
            assert(server.commit_dispatch_entered);
            server.commit_dispatch_completed = true;
            server.pipeline_reset(slot);
            switch (ended) {
                .send => {
                    server.tracer.count(.stream_rerenders_sent, 1);
                    if (conn.stream_event_written(event_len) == .sent) server.stream_sent(conn);
                },
                .unchanged => server.tracer.count(.stream_rerenders_unchanged, 1),
                .closed => {},
                .failed, .ended => unreachable,
            }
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
        pub fn stream_rerender_try(server: *Server) void {
            assert(server.sidecar_bus_wired);
            assert(!server.commit_dispatch_entered);
            const commits = &server.state_machine.storage.commits;
            const waiting = server.suspended_head != null;
            const stream = server.live.streams.next(
                server.tick_count,
                monotonic_ns(server),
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
            const request = &conn.request.?;
            // Pair: the stream was opened for a route to a live operation.
            const route = Server.native_route(request.method, request.path).?;
            assert(App.is_live(route.operation));
            assert(!route.operation.is_mutation());
            slot.kind = .stream;
            slot.connection = conn;
            slot.identity = conn.identity.?;
            slot.channel = channel;
            slot.pending_since = server.tick_count;
            slot.now_ms = server.state_machine.now_ms;
            Server.Failures.slot_reference_take(server, slot);
            switch (server.dispatch_sidecar_slot(slot, &route, request)) {
                .sent => stream_render_start(server, slot, conn),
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
        pub fn stream_time_limit(server: *Server, stream: u8) void {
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
        pub fn monotonic_ns(server: *const Server) u64 {
            return server.time.monotonic().ns;
        }

        /// Null when a stream's first page, answered with no session
        /// change, fits a stream's event (`stream_page_fits`: a stream
        /// never borrows a large buffer). Otherwise what its client is
        /// told, with a warning: a session change answered by a live
        /// operation is a violation; a page too long for a stream fails
        /// (a violation past what the SDK lets through, as for any page).
        pub fn stream_page_refused(slot: *const PipelineSlot) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            assert(slot.stream != null);
            const operation = @tagName(slot.sidecar.operation);
            if (slot.sidecar.handle_session != .none) {
                log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: .{s} opened a " ++
                    "stream and answered a session change", .{ slot.reference, operation });
                return .violation;
            }
            if (slot.sidecar.items_kept) return Server.Answers.stream_refused(slot);
            const html = slot.sidecar.html();
            if (http_response.stream_page_fits(html)) return null;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the page of .{s} " ++
                "is {d} bytes, a stream's limit is {d} (each line break takes more)", .{
                slot.reference,
                operation,
                html.len,
                http_response.stream_page_max,
            });
            // Pair: the SDK's `page_max` was held where the answer was
            // read (`sidecar_answer.zig`, `items_read`).
            assert(html.len <= http_response.answer_page_max);
            return .failed;
        }
    };
}
