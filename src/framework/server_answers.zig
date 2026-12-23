//! The server's answers to the browser's engine
//! (`docs/plans/client-travel.md`, sections 3 and 4): which form a
//! request's answer takes, whether a sidecar's list fits it, measured on
//! the items as the sidecar sent them before any write of the answer is
//! applied, and the answer written. The bytes are `kissly.zig`'s; this
//! file binds them to the pipeline. Its own file because `server.zig`
//! is near the blob limit. Functions that take the server
//! (`Server.Answers`), as `server_workers.zig`'s do.
//!
//! A project's pages use the engine when its build says so
//! (`App.engine_build`, `App.engine_page`: the seam the build fills).
//! A server whose build is zero has no engine: every request is
//! answered as before it, `Kissly-Request` only giving the order of
//! dispatch.
//!
//! The forms:
//!
//! - `page`: a navigation of a page that does not use the engine: one
//!   document, its html items joined (`App.encode_response`).
//! - `datastar`: a Datastar request: one patch event, its html items
//!   joined.
//! - `engine_event`: the engine's call (`Kissly-Request`), or its
//!   stream: one `kissly` event, every item apart, in the list's order.
//! - `engine_document`: a navigation of a page that uses the engine:
//!   the html items, then the answer script, with the policy header.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const failure_page = @import("failure_page.zig");
const http = @import("http.zig");
const http_response = @import("http_response.zig");
const kissly = @import("kissly.zig");
const protocol = @import("protocol.zig");
const sse = @import("sse.zig");
const marks = @import("marks.zig");
const server_file = @import("server.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

const CancelOutcome = server_file.CancelOutcome;

pub const Form = enum { page, datastar, engine_event, engine_document };

pub fn ServerAnswersType(comptime App: type, comptime Server: type) type {
    return struct {
        const PipelineSlot = Server.PipelineSlot;
        const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

        /// Which client a request is, from its parsed headers: the one
        /// place that decides it. With an engine, a request that carries
        /// `Kissly-Request` is the engine's, and a `Datastar-Request`
        /// beside it is ignored; without one, `Kissly-Request` gives only
        /// the order of dispatch, and the request is Datastar's or a
        /// navigation as its other headers say. Never both.
        pub const Client = struct { datastar: bool, engine: ?http.EngineRequest };

        pub fn client_of(parsed: anytype) Client {
            const engine: ?http.EngineRequest = if (App.engine_build != 0) parsed.engine else null;
            const datastar = parsed.is_datastar_request and engine == null;
            if (datastar) assert(engine == null);
            if (engine != null) assert(!datastar);
            return .{ .datastar = datastar, .engine = engine };
        }

        /// The form of the answer to the request on `conn`, routed to
        /// `operation`. `Server.try_dispatch` set `conn.engine` only
        /// for a server with an engine.
        pub fn form(conn: *const Connection, operation: App.Operation) Form {
            if (conn.engine != null) {
                assert(App.engine_build != 0);
                assert(!conn.is_datastar_request);
                return .engine_event;
            }
            if (conn.is_datastar_request) return .datastar;
            if (App.engine_page(operation)) return .engine_document;
            return .page;
        }

        /// Whether the answer read into `slot` keeps its list whole
        /// (`SidecarAnswer.Slot.items_kept`): an engine's form. Set
        /// before the answer is read. A submitted operation's or a
        /// cron's has no browser, and no list it may answer.
        pub fn items_kept(slot: *const PipelineSlot) bool {
            const conn = slot.connection orelse return false;
            return switch (form(conn, slot.sidecar.operation)) {
                .page, .datastar => false,
                .engine_event, .engine_document => true,
            };
        }

        /// The items of the kept list of `slot`.
        pub fn items(
            slot: *const PipelineSlot,
            out: *[protocol.items_max]kissly.Item,
        ) []const kissly.Item {
            return kissly.items_of(slot.sidecar.items(), out);
        }

        /// The stamp of the answer of `slot`: the server's build, and the
        /// sum the sidecar's list was read with
        /// (`handle_items_checksum`), the same as `kissly.sum`.
        pub fn stamp(slot: *const PipelineSlot) kissly.Stamp {
            assert(App.engine_build != 0);
            return .{ .build = App.engine_build, .sum = slot.sidecar.handle_items_checksum };
        }

        /// The bytes of the answer of `slot` in `form_value`, in the
        /// buffer it is written into: a call's headers and event; a
        /// document's header reserve and document.
        pub fn size(slot: *const PipelineSlot, form_value: Form) usize {
            var out: [protocol.items_max]kissly.Item = undefined;
            const list = items(slot, &out);
            return switch (form_value) {
                .engine_event => http_response.engine_event_size(list),
                .engine_document => http_response.engine_document_size(
                    list,
                    App.is_live(slot.sidecar.operation),
                ),
                .page, .datastar => unreachable,
            };
        }

        /// The html bytes of the list: what the SDK held to `page_max`
        /// (`answer.ts`), to tell a violation from a failure.
        fn html_size(list: []const kissly.Item) usize {
            var total: usize = 0;
            for (list) |item| {
                if (item.kind == .html) total += item.bytes.len;
            }
            return total;
        }

        /// Null when the engine's answer of `slot` fits its response, in
        /// a large buffer if not in the connection's own; a live
        /// operation's document fits as a stream's event too, so that a
        /// page that loads is a page whose updates fit. Otherwise, with
        /// a warning, the render's failure: an html over what the SDK
        /// lets through (`http_response.answer_page_max`) was refused,
        /// a violation, where the answer was read. Before
        /// `.execute_writes`: nothing is applied of an answer refused
        /// here.
        pub fn refused(slot: *const PipelineSlot, conn: *const Connection) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            assert(slot.stream == null);
            const form_value = form(conn, slot.sidecar.operation);
            var out: [protocol.items_max]kissly.Item = undefined;
            const list = items(slot, &out);
            const answer_size = size(slot, form_value);
            const live = App.is_live(slot.sidecar.operation);
            const fits_buffer = answer_size <= http.response_large_max;
            const fits_stream = form_value != .engine_document or !live or
                http_response.engine_stream_event_fits(list);
            if (fits_buffer and fits_stream) return null;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the engine's " ++
                "{s} of .{s} is {d} bytes, the limit is {d}{s}", .{
                slot.reference,
                @tagName(form_value),
                @tagName(slot.sidecar.operation),
                if (fits_buffer) kissly.event_size(list) else answer_size,
                if (fits_buffer) http_response.engine_stream_event_max else http.response_large_max,
                if (fits_buffer) " for a live page's event" else "",
            });
            // Pair: the SDK's `page_max` was held where the answer was
            // read (`sidecar_answer.zig`, `items_read`).
            if (constants.verify) assert(html_size(list) <= http_response.answer_page_max);
            return .failed;
        }

        /// As `refused`, for a stream's render: its event within a
        /// stream's (`http_response.engine_stream_event_fits`).
        pub fn stream_refused(slot: *const PipelineSlot) ?CancelOutcome {
            assert(slot.stage == .handle_pending);
            assert(slot.stream != null);
            var out: [protocol.items_max]kissly.Item = undefined;
            const list = items(slot, &out);
            if (http_response.engine_stream_event_fits(list)) return null;
            log.mark.warn("ref={x:0>32}: sidecar: handle RESULT refused: the event of .{s} " ++
                "is {d} bytes, a stream's limit is {d}", .{
                slot.reference,
                @tagName(slot.sidecar.operation),
                kissly.event_size(list),
                http_response.engine_stream_event_max,
            });
            // Pair: the SDK's `page_max` was held where the answer was
            // read (`sidecar_answer.zig`, `items_read`).
            if (constants.verify) assert(html_size(list) <= http_response.answer_page_max);
            return .failed;
        }

        /// Whether the connection's own buffer holds the engine's answer
        /// of `slot`, which `refused` let through: else a large one is
        /// reserved (`page_buffer_reserve`).
        pub fn fits_connection(slot: *const PipelineSlot, conn: *const Connection) bool {
            return size(slot, form(conn, slot.sidecar.operation)) <= http.send_buf_max;
        }

        /// Pair: `item_check` (`sidecar_answer.zig`) refused a js or
        /// signals item with a line break, which would end its data line
        /// (`kissly.event_write`), or with a `<`, which could end the
        /// answer script (`kissly.script_write`). Walks of the items:
        /// called with `constants.verify` only.
        fn items_verify(list: []const kissly.Item) void {
            for (list) |item| {
                if (item.kind == .html) continue;
                assert(std.mem.indexOfAny(u8, item.bytes, "\r\n") == null);
                assert(std.mem.indexOfScalar(u8, item.bytes, '<') == null);
            }
        }

        /// Write the engine's answer of `slot` into `send_buf`, the
        /// buffer `page_buffer_reserve` chose, with `set_cookie`.
        pub fn write(
            slot: *const PipelineSlot,
            conn: *const Connection,
            send_buf: []u8,
            set_cookie: ?[]const u8,
        ) http_response.Response {
            const form_value = form(conn, slot.sidecar.operation);
            var out: [protocol.items_max]kissly.Item = undefined;
            const list = items(slot, &out);
            // Pair: `refused` and `page_buffer_reserve` sized the buffer.
            // `size` walks the list: paranoia, verify only.
            const answer_size = if (constants.verify) size(slot, form_value) else send_buf.len;
            if (constants.verify) items_verify(list);
            assert(answer_size <= send_buf.len);
            const stamp_value = stamp(slot);
            switch (form_value) {
                .engine_event => {
                    var pos = sse.encode_headers(send_buf, set_cookie);
                    pos += kissly.event_write(send_buf[pos..], stamp_value, list);
                    assert(pos <= answer_size);
                    return .{ .offset = 0, .len = @intCast(pos), .keep_alive = false };
                },
                .engine_document => {
                    const live = App.is_live(slot.sidecar.operation);
                    const body = send_buf[http_response.header_reserve..];
                    const len = kissly.document_write(body, stamp_value, live, list);
                    if (constants.verify) {
                        assert(http_response.header_reserve + len == answer_size);
                    }
                    assert(http_response.header_reserve + len <= send_buf.len);
                    return http_response.backfill_headers(send_buf, len, set_cookie, true);
                },
                .page, .datastar => unreachable,
            }
        }

        /// Write the stream's event of `slot` at `sse.stream_event_offset`
        /// of `conn.send_buf`, for `stream_open_written` or
        /// `stream_event_written`: its length.
        pub fn stream_event_write(slot: *const PipelineSlot, conn: *Connection) usize {
            assert(conn.engine != null);
            var out: [protocol.items_max]kissly.Item = undefined;
            const list = items(slot, &out);
            // Pair: `stream_refused` refused an event that does not fit.
            // Walks of the list, up to 64 KiB: paranoia, verify only.
            if (constants.verify) assert(http_response.engine_stream_event_fits(list));
            if (constants.verify) items_verify(list);
            const len = kissly.event_write(
                conn.send_buf[sse.stream_event_offset..],
                stamp(slot),
                list,
            );
            if (constants.verify) assert(len == kissly.event_size(list));
            return len;
        }

        /// Whether a native handler's page, for the engine's call, fits
        /// a connection's buffer as one `kissly` event of one html item
        /// (`native_write`). A native handler renders one page (Open 4 of
        /// `docs/plans/client-travel.md`): the engine reads it as a list
        /// of one.
        pub fn native_fits(html: []const u8) bool {
            const list = [_]kissly.Item{.{ .kind = .html, .bytes = html }};
            return http_response.engine_event_size(&list) <= http.send_buf_max;
        }

        /// The most bytes of a native page of one line that
        /// `native_fits`: a connection's buffer less the event stream's
        /// headers and the event's framing. Each line break takes a data
        /// line of its own. For the warning that names the limit.
        pub const native_page_max: u32 = http.send_buf_max - sse.headers_max -
            (kissly.event_empty_size + kissly.html_line_overhead);

        /// Write a native handler's page, rendered into the scratch
        /// buffer (`App.render_buf_for_response`), as the engine's call's
        /// answer into `conn.send_buf`.
        pub fn native_write(
            conn: *Connection,
            html: []const u8,
            set_cookie: ?[]const u8,
        ) http_response.Response {
            assert(conn.engine != null);
            // A walk of the page: `native_fits` said so at the caller.
            if (constants.verify) assert(native_fits(html));
            const list = [_]kissly.Item{.{ .kind = .html, .bytes = html }};
            const stamp_value: kissly.Stamp = .{
                .build = App.engine_build,
                .sum = kissly.sum(&list),
            };
            var pos = sse.encode_headers(&conn.send_buf, set_cookie);
            pos += kissly.event_write(conn.send_buf[pos..], stamp_value, &list);
            return .{ .offset = 0, .len = @intCast(pos), .keep_alive = false };
        }

        /// Answer the engine's call on `conn` with one of its notices
        /// (`failure_page.write_engine`), the connection closed after it.
        pub fn notice_respond(
            server: *const Server,
            conn: *Connection,
            notice: failure_page.Notice,
        ) void {
            assert(conn.state == .ready);
            assert(conn.engine != null);
            assert(notice == .out_of_date or notice == .not_done);
            const cookie_header = http_response.format_cookie_header(
                &conn.identity.?,
                .none,
                server.state_machine.secret_key,
            );
            const len = failure_page.write_engine(
                &conn.send_buf,
                notice,
                App.engine_build,
                if (cookie_header.len > 0) cookie_header.slice() else null,
                null,
                null,
            );
            conn.keep_alive = false;
            conn.set_response(0, len);
        }
    };
}
