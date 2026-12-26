//! The server's prefetch: runs the queries of a sidecar operation's
//! `prefetch` and puts their rows in its handle_render CALL. Of one round
//! trip the queries are the build's (`execute_prefetch_queries`), of two
//! the sidecar's declarations, one at a time (`execute_prefetch_query`).
//! And what a failed one is told as (`Failure`). Its own file because
//! `server.zig` is near the blob limit. Functions the server calls
//! (`Server.Prefetch`); when they run, and what a failure ends, is the
//! server's.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const marks = @import("marks.zig");
const parse = @import("parse.zig");
const prefetch_params = @import("prefetch_params.zig");
const project = @import("project.zig");
const protocol = @import("protocol.zig");
const sidecar_dispatch = @import("sidecar_dispatch.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

const SideEffect = @import("authorizer.zig").SideEffect;
const FailureCause = @import("failure_record.zig").Cause;

pub fn ServerPrefetchType(comptime App: type, comptime Server: type) type {
    return struct {
        const Storage = std.meta.Child(
            @FieldType(std.meta.Child(@FieldType(Server, "state_machine")), "storage"),
        );
        const HandleRender = sidecar_dispatch.HandleRenderType(App.body_max);
        const SidecarAnswer = @import("sidecar_answer.zig").SidecarAnswerType(App);

        /// Why a prefetch failed, as the operation's failure record says
        /// it. `query_failed` until a query for one row (`db.query`)
        /// finds a second: that has a cause of its own and a text that
        /// names the query. It is not a guess gone wrong, as another
        /// failure of a one-trip prefetch may be: the query can find
        /// several rows, and is the developer's to change.
        pub const Failure = struct {
            cause: FailureCause = .query_failed,
            text_buf: [protocol.failure_text_max]u8 = undefined,
            text_len: u16 = 0,

            /// What the record is given. The text is this struct's.
            pub fn told(failure: *const Failure) Server.Failures.Failure {
                if (failure.cause == .query_several_rows) assert(failure.text_len > 0);
                return .{
                    .cause = failure.cause,
                    .text = failure.text_buf[0..failure.text_len],
                };
            }

            /// `sql`, the `index`th query of `operation`'s prefetch, is
            /// for one row and found a second. Named by the key the
            /// prefetch returns it under. Its parameters are left out:
            /// they are the request's data. A text too long is cut in its
            /// SQL, which is last.
            fn several_rows_set(
                failure: *Failure,
                reference: u128,
                operation: App.Operation,
                index: usize,
                sql: []const u8,
            ) void {
                const said = "a query for one row, found a second (read a list with queryAll)";
                failure.cause = .query_several_rows;
                failure.text_set(reference, operation, index, said, sql);
            }

            /// The query asked for the clock or for randomness. The cause
            /// stays `query_failed`, and the text says what to write.
            fn refused_set(
                failure: *Failure,
                reference: u128,
                operation: App.Operation,
                index: usize,
                effect: SideEffect,
                sql: []const u8,
            ) void {
                assert(failure.cause == .query_failed);
                failure.text_set(reference, operation, index, effect.words(), sql);
            }

            fn text_set(
                failure: *Failure,
                reference: u128,
                operation: App.Operation,
                index: usize,
                said: []const u8,
                sql: []const u8,
            ) void {
                assert(failure.text_len == 0);
                assert(sql.len > 0);
                const keys = App.prefetch_keys[@intFromEnum(operation)];
                var stream = std.io.fixedBufferStream(&failure.text_buf);
                // A full buffer cuts the text: the rest is not written.
                stream.writer().print("[prefetch] .{s}: \"{s}\", {s}: {s}", .{
                    @tagName(operation),
                    // The build's names, in the prefetch's order. A
                    // sidecar that declared more queries has none.
                    if (index < keys.len) keys[index] else "?",
                    said,
                    sql,
                }) catch {};
                failure.text_len = @intCast(stream.pos);
                assert(failure.text_len > 0);
                log.mark.warn("ref={x:0>32}: prefetch query failed: {s}", .{
                    reference,
                    failure.text_buf[0..failure.text_len],
                });
            }
        };

        /// Execute prefetch SQL queries and serialize row sets into
        /// rows_buf, and the parameters each query was given into
        /// params_buf (layout: `sidecar_dispatch.Route.params`). Null
        /// if the parameters do not fit or a query fails (bad SQL, rows
        /// that do not fit, a second row for `db.query`); nothing has
        /// been changed, the queries only read. `failure` then says which
        /// (`Failure`). A failed query is never passed on as an empty row
        /// set: a handler cannot tell that from an empty table.
        pub fn execute_prefetch_queries(
            storage: *Storage,
            spec: *const project.PrefetchSpec,
            msg: *const App.Message,
            context: *const protocol.OperationContext,
            path_params: *const parse.RouteParams,
            target_query: []const u8,
            body: []const u8,
            rows_buf: *[HandleRender.rows_max]u8,
            params_buf: *[sidecar_dispatch.handle_render_params_max]u8,
            reference: u128,
            failure: *Failure,
        ) ?struct { rows_len: usize, row_set_count: u8, params_len: usize } {
            assert(reference != 0);
            assert(spec.queries.len <= std.math.maxInt(u8));
            var rows_pos: usize = 0;
            const row_set_count: u8 = @intCast(spec.queries.len);
            params_buf[0] = row_set_count;
            var params_pos: usize = 1;

            for (spec.queries, 0..) |query, index| {
                var param_buf: [4096]u8 = undefined;
                const params = prefetch_params.assemble_query_params(
                    App.Message,
                    query.params,
                    msg,
                    context,
                    path_params,
                    target_query,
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
                    if (storage.raw_several_rows) {
                        failure.several_rows_set(reference, msg.operation, index, query.sql);
                        return null;
                    }
                    if (storage.raw_refused) |effect| {
                        failure.refused_set(reference, msg.operation, index, effect, query.sql);
                        return null;
                    }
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

        /// Run the query declared at `pos`, the prefetch's `index`th,
        /// against storage, and append its row set to `rows_buf`. Advances `pos` past the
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
        pub fn execute_prefetch_query(
            server: *Server,
            reference: u128,
            operation: App.Operation,
            index: usize,
            data: []const u8,
            pos: *usize,
            rows_buf: []u8,
            rows_pos: *usize,
            failure: *Failure,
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
                if (server.state_machine.storage.raw_several_rows) {
                    failure.several_rows_set(reference, operation, index, declaration.sql);
                    return false;
                }
                if (server.state_machine.storage.raw_refused) |effect| {
                    failure.refused_set(reference, operation, index, effect, declaration.sql);
                    return false;
                }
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
    };
}
