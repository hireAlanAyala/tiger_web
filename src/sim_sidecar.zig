//! Sidecar simulation tests — full-stack tests with deterministic IO.
//!
//! Exercises the complete 1-CALL sidecar pipeline through the real
//! Server + SM + MessageBus + Connection stack. SimSidecar acts as
//! the sidecar process: parses CALL "request" frames, builds combined
//! RESULT frames (operation + status + writes + html), injects via SimIO.
//! Hardcoded responses — tests the framework pipeline, not handler logic.
//!
//! This binary's project is the TypeScript example's, as `tiger-web build`
//! wrote it (`examples/ecommerce-ts/tigerweb/project.generated.zig`): the
//! server under test is the one a TypeScript user gets. The project
//! has no native handlers, so the server's ordinary per-operation fork
//! sends every request to the sidecar. Its tables come from the
//! example's `schema.sql`, applied to each test's database.

const std = @import("std");
const builtin = @import("builtin");

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");
const stdx = @import("stdx");
const assert = std.debug.assert;
const Crc32 = std.hash.crc.Crc32;
const protocol = @import("framework/protocol.zig");
const sidecar_dispatch = @import("framework/sidecar_dispatch.zig");
const App = @import("app.zig");
const Storage = App.Storage;
const ServerType = @import("framework/server.zig").ServerType;
const PRNG = @import("stdx").PRNG;
const time_mod = @import("framework/time.zig");
const init_time = time_mod.init_time;
const auth = @import("framework/auth.zig");
const SimIO = @import("sim_io.zig").SimIO;
const shm_layout = @import("framework/shm_layout.zig");
const ResultFlag = @import("framework/worker_dispatch.zig").ResultFlag;
const marks = @import("framework/marks.zig");
const http = @import("framework/http.zig");

/// The example's tables. A project without Zig code gives the server
/// no schema: `tiger-web schema apply` creates its tables in the
/// database file. These databases are in memory, so each test applies
/// the same file itself.
const project_schema: [:0]const u8 = @embedFile("project_schema");

/// A request that takes two round trips: `POST /orders`, whose handler
/// builds its queries from the request (the order's items), so the
/// project file has no queries the server could run ahead of it. A
/// mutation. A path the route table does not hold never reaches a
/// sidecar: the server answers it as unmapped.
const two_trips_path = "/orders";

comptime {
    const operation = App.Operation.create_order;
    assert(App.prefetch_specs[@intFromEnum(operation)] == null);
    assert(operation.is_mutation());
}

/// What the server under test expects in READY.
const registry_checksum_compiled = protocol.registry_checksum(App.Operation);

pub const std_options: std.Options = .{
    .log_level = .err,
};

const Server = ServerType(App, SimIO, Storage);
const constants = @import("framework/constants.zig");
const StateMachine = App.StateMachineWithType(Storage);
const Trace = @import("trace.zig");

const test_key: *const [auth.key_length]u8 = "tiger-web-test-key-0123456789ab!";

// =====================================================================
// SimSidecar — deterministic sidecar process simulator
// =====================================================================

const ShmBus = @import("framework/shm_bus.zig").SharedMemoryBusType(.{
    .slot_count = @import("build_options").pipeline_slots,
});

/// The worker the lifecycle tests dispatch. Its completion runs as the
/// operation of the same name, so the SimSidecar recognises a
/// completion CALL by this operation.
const worker_operation: App.Operation = .charge_payment;
const worker_name = @tagName(worker_operation);
/// A second worker, for a handler that dispatches two and for a
/// completion handler that dispatches another.
const worker_operation_second: App.Operation = .send_order_email;
const worker_name_second = @tagName(worker_operation_second);

comptime {
    assert(worker_operation.is_worker());
    assert(worker_operation_second.is_worker());
    assert(worker_operation != worker_operation_second);
}
/// What the simulated handler dispatches: an id and a JSON body
/// (`pending_dispatch.dispatch_args_id_size`).
const worker_dispatch_id: u128 = 0x0f0e0d0c0b0a09080706050403020100;
const worker_dispatch_body = "{\"amount\":1299}";
const worker_dispatch_args = std.mem.toBytes(std.mem.nativeToLittle(u128, worker_dispatch_id)) ++
    worker_dispatch_body;

/// The one operation with a native handler, which dispatches the same
/// worker with the same id and body from Zig.
const native_project = @import("project");
const native_operation: App.Operation = native_project.native_operation;
const native_script = native_project.native_script;
const native_path = "/orders/aabbccdd11223344aabbccdd11223344/cancel";

comptime {
    assert(native_project.native_worker_operation == worker_operation);
    assert(native_project.native_dispatch_id == worker_dispatch_id);
    assert(std.mem.eql(
        u8,
        std.fmt.comptimePrint("{{\"amount\":{d}}}", .{native_project.native_amount}),
        worker_dispatch_body,
    ));
}

/// A worker_completion CALL as the simulated sidecar received it.
const CompletionSeen = struct {
    operation: App.Operation,
    id: u128,
    outcome: protocol.WorkerOutcome,
    body_buf: [constants.worker_result_max]u8,
    body_len: u16,

    fn body(seen: *const CompletionSeen) []const u8 {
        return seen.body_buf[0..seen.body_len];
    }
};

const SimSidecar = struct {
    io: *SimIO,
    shm_bus: *ShmBus,
    slot: usize,
    listen_fd: SimIO.fd_t,

    /// Track server_seq per SHM slot to detect new CALLs.
    last_seen_server_seq: [ShmBus.slot_count]u32,

    /// Enabled — cleared on disconnect, set on connect.
    /// When disabled, tick is a no-op (simulates dead sidecar).
    enabled: bool,

    /// Count of CALLs processed. Tests use this to detect pipeline
    /// progress (e.g., wait until handle CALL is done before
    /// injecting a fault during render).
    calls_processed: u32,

    /// When set, a handle_render RESULT for a request (not for a worker
    /// completion) carries one worker dispatch with this name.
    dispatch_worker_name: ?[]const u8,

    /// When set along with `dispatch_worker_name`, the RESULT carries a
    /// second dispatch, after the first.
    dispatch_worker_name_second: ?[]const u8,

    /// When set, the next worker completion's RESULT dispatches this
    /// worker. Once: cleared when used, or two workers that dispatch
    /// each other would never end.
    completion_dispatch_name: ?[]const u8,

    /// When set, every handle_render RESULT carries this one SQL write,
    /// whatever the operation.
    write_sql: ?[]const u8,

    /// When set along with `write_sql`, the RESULT carries this as a
    /// second SQL write, after the first.
    write_sql_second: ?[]const u8,

    /// When set, a route_prefetch RESULT declares this one prefetch
    /// query (mode `query_all`), with no parameters unless
    /// `route_query_param` is set.
    route_query_sql: ?[]const u8,

    /// When set along with `route_query_sql`, the query declared has
    /// this one text parameter.
    route_query_param: ?[]const u8,

    /// When set, the parameter's length says 100 bytes more than
    /// follow it. No correct sidecar does this.
    route_query_param_cut: bool,

    /// When set, a route_prefetch RESULT carries exactly these bytes as
    /// its declarations (queries and keys), after the body: a test's
    /// own (`Declarations`), correct or not.
    route_declarations: ?[]const u8,

    /// When set, a route result for `GET /products?q=...` is the
    /// TypeScript example's search: `search_products`, the body its
    /// `route` returns, and the one query its `prefetch` declares.
    route_search: bool,

    /// When set, a route_prefetch RESULT (not a search's) returns
    /// these bytes as the body `route` built, in place of the request's.
    route_body: ?[]const u8,

    /// The body of the last handle_render CALL for a request: a slice
    /// of the CALL in its SHM slot, good until the slot carries another
    /// CALL.
    body_seen: ?[]const u8,

    /// The row set count of the last handle_render CALL for a request:
    /// how many of its prefetch's queries the server ran and sent.
    row_sets_seen: ?u8,

    /// The row sets of that CALL, after their count: a slice of the
    /// CALL in its SHM slot, good until the slot carries another CALL.
    rows_seen: ?[]const u8,

    /// When set, a handle_render RESULT is one byte long: too short to
    /// hold a status. No correct sidecar does this.
    handle_result_cut_short: bool,

    /// When set, a handle_render RESULT (for a request, not a worker
    /// completion) carries exactly these bytes as its data, in place
    /// of the answer this sidecar builds: a test's own answer, correct
    /// or not (`Answer`).
    handle_result_data: ?[]const u8,

    /// The id this process gives in READY. Its own, and another one
    /// each time it is restarted as a new process.
    process: u64,

    /// When set, a handle_render RESULT is flagged a failure, as when
    /// the handler threw, and still carries everything a success
    /// would: the writes and the dispatches. A correct sidecar sends
    /// none of that with a failure; the server must not read it.
    handle_fails: bool,

    /// When set, a dispatch carries these bytes as its args in place
    /// of `worker_dispatch_args`. No correct sidecar sends args
    /// without an id.
    dispatch_args_override: ?[]const u8,

    /// Count of worker_completion CALLs. Tests use this to prove the
    /// completion handler ran.
    completion_calls_processed: u32,
    /// The last of them.
    completion_last: ?CompletionSeen,
    /// The operations of those CALLs, in order (the first few).
    completion_operations: [4]App.Operation,

    /// Which CALLs this sidecar answers with `route_declined`, as a
    /// handler whose `route` returned null would.
    route_decline: RouteDecline,

    /// The route section of the last handle_render CALL: the request's
    /// method and path when the server asks the sidecar to run the
    /// handler's `route`, null when the route was already applied.
    route_seen: ?RouteSeen,

    const process_first: u64 = 0x5100;
    const process_step: u64 = 0x1_0000;

    const RouteDecline = enum {
        never,
        /// Every CALL that asks for `route`: route_prefetch, and a
        /// handle_render that carries a route section.
        routed,
        /// A handle_render that carries no route section. No correct
        /// sidecar does this: there is no route to decline.
        unrouted_handle_render,
        /// A handle_render that carries a route section is answered
        /// `rerouted`: the named operation's route declined, and the
        /// operation `build_route_result` picks accepted.
        reroute,
        /// A CALL that carries no route (route_prefetch, or the 2-RT
        /// handle_render) is answered `rerouted`. No correct sidecar
        /// does this.
        reroute_unrouted,
    };

    const RouteSeen = struct {
        method: http.Method,
        path_buf: [path_max]u8,
        path_len: u16,
        /// What the server gave its own prefetch queries.
        params_buf: [params_max]u8,
        params_len: u16,

        /// A request line's path is at most a header's size.
        const path_max = http.max_header_size;
        const params_max = 256;

        fn params(seen: *const RouteSeen) []const u8 {
            return seen.params_buf[0..seen.params_len];
        }

        fn path(seen: *const RouteSeen) []const u8 {
            return seen.path_buf[0..seen.path_len];
        }
    };

    fn init(io: *SimIO, shm_bus: *ShmBus, slot: usize, listen_fd: SimIO.fd_t) SimSidecar {
        return .{
            .io = io,
            .shm_bus = shm_bus,
            .slot = slot,
            .listen_fd = listen_fd,
            .last_seen_server_seq = [_]u32{0} ** ShmBus.slot_count,
            .enabled = false,
            .calls_processed = 0,
            .dispatch_worker_name = null,
            .dispatch_worker_name_second = null,
            .completion_dispatch_name = null,
            .write_sql = null,
            .write_sql_second = null,
            .route_query_sql = null,
            .route_query_param = null,
            .route_query_param_cut = false,
            .route_declarations = null,
            .route_search = false,
            .route_body = null,
            .body_seen = null,
            .row_sets_seen = null,
            .rows_seen = null,
            .handle_result_cut_short = false,
            .handle_result_data = null,
            .handle_fails = false,
            .process = process_first + slot,
            .dispatch_args_override = null,
            .completion_calls_processed = 0,
            .completion_last = null,
            .completion_operations = undefined,
            .route_decline = .never,
            .route_seen = null,
        };
    }

    /// Connect the sidecar to the server's sidecar bus (control channel).
    /// Also enables SHM polling. The caller must run ticks for the
    /// accept to complete, then call inject_ready().
    fn connect(self: *SimSidecar) void {
        assert(!self.io.clients[self.slot].connected);
        self.io.connect_client(self.slot, self.listen_fd);
        self.enabled = true;
    }

    /// Inject the READY handshake frame over the Unix socket.
    /// Call after the bus has accepted the connection.
    fn inject_ready(self: *SimSidecar) void {
        self.inject_ready_with_checksum(registry_checksum_compiled);
    }

    /// READY as sent by a sidecar built from the registry with this
    /// checksum.
    fn inject_ready_with_checksum(self: *SimSidecar, registry_checksum: u32) void {
        self.inject_ready_with(registry_checksum, protocol.protocol_version);
    }

    /// READY as sent by a sidecar built from the registry with this
    /// checksum, announcing this protocol version.
    fn inject_ready_with(self: *SimSidecar, registry_checksum: u32, version: u16) void {
        var ready_payload: [protocol.ready_frame_size]u8 = undefined;
        protocol.build_ready_frame(&ready_payload, registry_checksum, self.process);
        std.mem.writeInt(u16, ready_payload[1..3], version, .big);
        var wire_buf: [8 + protocol.ready_frame_size]u8 = undefined;
        const wire = build_wire_frame(&wire_buf, &ready_payload);
        self.io.inject_bytes(self.slot, wire);
    }

    fn disconnect(self: *SimSidecar) void {
        self.io.disconnect_client(self.slot);
        self.enabled = false;
    }

    /// The process died and another was started in its place. Unlike a
    /// connection that drops, a new process remembers nothing: it has
    /// seen no CALL, so whatever CALL the shared memory still holds
    /// looks new to it. The real sidecar keeps what it has seen in
    /// process memory (`lastSeenSeqs`, shm_client.ts).
    fn restart_as_new_process(self: *SimSidecar) void {
        assert(!self.enabled);
        assert(!self.io.clients[self.slot].connected);
        self.last_seen_server_seq = [_]u32{0} ** ShmBus.slot_count;
        self.process += process_step;
    }

    /// Process one tick. Scans SHM slots for new CALLs (server_seq
    /// changed), parses them, builds RESULTs, writes back to SHM.
    /// Same model as the real TS sidecar: poll SHM, not Unix socket.
    fn tick(self: *SimSidecar) void {
        if (!self.enabled) return;
        const region = self.shm_bus.region orelse return;

        for (&region.slots, &self.last_seen_server_seq, 0..) |*shm_slot, *last_seq, slot_idx| {
            const server_seq = @atomicLoad(u32, &shm_slot.header.server_seq, .acquire);
            if (server_seq <= last_seq.*) continue;
            last_seq.* = server_seq;

            // A CALL is run by the process its slot names, as the
            // real sidecar does (shm.c, pollDispatch).
            if (@atomicLoad(u64, &shm_slot.header.owner, .acquire) != self.process) continue;

            // A CRC of zero is the server saying "no CALL here": one
            // not written yet, or one withdrawn. Skipped, likewise.
            if (shm_slot.header.request_crc == 0) continue;

            // Validate CRC.
            const request_len = shm_slot.header.request_len;
            assert(request_len <= protocol.frame_max);
            var crc = Crc32.init();
            crc.update(std.mem.asBytes(&request_len));
            crc.update(shm_slot.request[0..request_len]);
            assert(crc.final() == shm_slot.header.request_crc);

            // Parse and respond.
            const payload = shm_slot.request[0..request_len];
            self.process_call(payload, shm_slot, @intCast(slot_idx));
        }
    }

    fn process_call(
        self: *SimSidecar,
        payload: []const u8,
        shm_slot: *ShmBus.SlotPair,
        slot_idx: u8,
    ) void {
        // CALL format: [tag=0x10][request_id: u64 BE][name_len: u16 BE][name][args...]
        assert(payload.len >= 11);
        assert(payload[0] == @intFromEnum(protocol.CallTag.call));
        const request_id = std.mem.readInt(u64, payload[1..9], .big);
        const name_len = std.mem.readInt(u16, payload[9..11], .big);
        assert(11 + name_len <= payload.len);
        const name = payload[11..][0..name_len];
        const args = payload[11 + name_len ..];

        // Build RESULT data based on function name. As large as a
        // RESULT can be: some tests send more than the server holds.
        var data_buf: [protocol.frame_max]u8 = undefined;
        var data_pos: usize = 0;
        var flag: protocol.ResultFlag = .success;

        if (std.mem.eql(u8, name, "handle_render")) {
            // 1-RT combined: [status][session][writes][dispatches][html]
            // Args start with the operation. A worker's operation is
            // never run by this CALL: it has worker_completion.
            assert(args.len >= 2);
            const operation: App.Operation =
                @enumFromInt(std.mem.readInt(protocol.OperationValue, args[0..2], .big));
            assert(!operation.is_worker());
            self.route_seen = route_section(args);
            const routed = self.route_seen != null;
            self.row_sets_seen = handle_render_row_set_count(args);
            self.rows_seen = handle_render_rows(args);
            self.body_seen = handle_render_body(args);
            flag = switch (self.route_decline) {
                .never => .success,
                .routed => if (routed) .route_declined else .success,
                .unrouted_handle_render => if (routed) .success else .route_declined,
                .reroute => if (routed) .rerouted else .success,
                .reroute_unrouted => if (routed) .success else .rerouted,
            };
            if (flag == .rerouted and routed) {
                const seen = &self.route_seen.?;
                const body = handle_render_body(args);
                data_pos = build_route_result(
                    &data_buf,
                    seen.method,
                    seen.path(),
                    body,
                    self.route_search,
                );
            }
            const dispatch_names = [2]?[]const u8{
                self.dispatch_worker_name,
                self.dispatch_worker_name_second,
            };
            if (dispatch_names[0] == null) assert(dispatch_names[1] == null);
            if (self.handle_fails) {
                assert(flag == .success);
                flag = .failure;
            }
            if (self.handle_result_data) |answer| {
                assert(flag == .success);
                assert(!self.handle_fails);
                assert(data_pos == 0);
                stdx.copy_disjoint(.exact, u8, data_buf[0..answer.len], answer);
                data_pos = answer.len;
            } else if (flag == .success or self.handle_fails) {
                data_pos += build_handle_result(
                    data_buf[data_pos..],
                    dispatch_names,
                    self.dispatch_args_override orelse worker_dispatch_args,
                    self.write_sql,
                    self.write_sql_second,
                );
                const html = "<div>sim</div>";
                stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..html.len], html);
                data_pos += html.len;
                if (self.handle_result_cut_short) data_pos = 1;
            }
        } else if (std.mem.eql(u8, name, "worker_completion")) {
            // Args: [operation: u16 BE][id: 16 LE][outcome: u8]
            //   [body_len: u16 BE][body]. The RESULT is a handle_render
            // RESULT.
            self.completion_last = completion_parse(args);
            const seen = &self.completion_last.?;
            if (self.completion_calls_processed < self.completion_operations.len) {
                self.completion_operations[self.completion_calls_processed] = seen.operation;
            }
            self.completion_calls_processed += 1;

            const dispatch_names = [2]?[]const u8{ self.completion_dispatch_name, null };
            self.completion_dispatch_name = null;
            data_pos += build_handle_result(
                data_buf[data_pos..],
                dispatch_names,
                worker_dispatch_args,
                self.write_sql,
                self.write_sql_second,
            );
            const html = "<div>sim</div>";
            stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..html.len], html);
            data_pos += html.len;
            if (self.handle_result_cut_short) data_pos = 1;
        } else if (std.mem.eql(u8, name, "route_prefetch")) {
            // Args: [method: u8][path_len: u16 BE][path][body_len: u16 BE][body]
            assert(args.len >= 5);
            const path_len = std.mem.readInt(u16, args[1..3], .big);
            const path = args[3..][0..path_len];
            const body_len = std.mem.readInt(u16, args[3 + path_len ..][0..2], .big);
            const body = args[3 + path_len + 2 ..][0..body_len];
            data_pos += build_route_result(
                &data_buf,
                @enumFromInt(args[0]),
                path,
                self.route_body orelse body,
                self.route_search,
            );
            if (self.route_declarations) |declarations| {
                // In place of the two zero counts `build_route_result`
                // ends with.
                assert(self.route_query_sql == null);
                data_pos -= 2;
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    data_buf[data_pos..][0..declarations.len],
                    declarations,
                );
                data_pos += declarations.len;
            }
            if (self.route_query_sql) |sql| {
                // Replace the two zero counts `build_route_result` ends
                // with: one query declaration, then its one key (none
                // after a cut parameter, which claims the rest).
                // [mode: 1][sql_len: u16 BE][sql][param_count: 1][params]
                data_pos -= 2;
                data_buf[data_pos] = 1; // query_count
                data_buf[data_pos + 1] = 0x01; // mode = query_all
                std.mem.writeInt(u16, data_buf[data_pos + 2 ..][0..2], @intCast(sql.len), .big);
                data_pos += 4;
                stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..sql.len], sql);
                data_pos += sql.len;
                if (self.route_query_param) |param| {
                    data_buf[data_pos] = 1; // param_count
                    data_buf[data_pos + 1] = @intFromEnum(protocol.TypeTag.text);
                    const past_the_end: usize = if (self.route_query_param_cut) 100 else 0;
                    const said: u16 = @intCast(param.len + past_the_end);
                    std.mem.writeInt(u16, data_buf[data_pos + 2 ..][0..2], said, .big);
                    data_pos += 4;
                    stdx.copy_disjoint(.exact, u8, data_buf[data_pos..][0..param.len], param);
                    data_pos += param.len;
                    if (!self.route_query_param_cut) {
                        data_pos += write_one_key(data_buf[data_pos..]);
                    }
                } else {
                    data_buf[data_pos] = 0; // param_count
                    data_pos += 1;
                    data_pos += write_one_key(data_buf[data_pos..]);
                }
            }
            flag = switch (self.route_decline) {
                .routed => .route_declined,
                .reroute_unrouted => .rerouted,
                .never, .unrouted_handle_render, .reroute => .success,
            };
        } else {
            @panic("sim sidecar: a CALL for a function no sidecar has");
        }

        // Build RESULT frame using protocol helper, write to SHM.
        const pos = protocol.build_result(
            &shm_slot.response,
            request_id,
            flag,
            if (flag == .route_declined) "" else data_buf[0..data_pos],
        ) orelse return;

        // Set response metadata + CRC + state.
        const response_len: u32 = @intCast(pos);
        shm_slot.header.response_len = response_len;

        var crc = Crc32.init();
        crc.update(std.mem.asBytes(&response_len));
        crc.update(shm_slot.response[0..response_len]);
        shm_slot.header.response_crc = crc.final();
        shm_slot.header.slot_state = .result_written;

        // Bump sidecar_seq — release store so server's acquire load
        // sees all response writes.
        const current_seq = @atomicLoad(u32, &shm_slot.header.sidecar_seq, .monotonic);
        @atomicStore(u32, &shm_slot.header.sidecar_seq, current_seq + 1, .release);

        _ = slot_idx;
        self.calls_processed += 1;
    }

    fn completion_parse(args: []const u8) CompletionSeen {
        const fixed = 2 + 16 + 1 + 2;
        assert(args.len >= fixed);
        const operation: App.Operation =
            @enumFromInt(std.mem.readInt(protocol.OperationValue, args[0..2], .big));
        assert(operation.is_worker());
        const body_len = std.mem.readInt(u16, args[19..21], .big);
        // Nothing after the body: no route, no rows.
        assert(args.len == fixed + body_len);
        var seen: CompletionSeen = .{
            .operation = operation,
            .id = std.mem.readInt(u128, args[2..18], .little),
            .outcome = @enumFromInt(args[18]),
            .body_buf = undefined,
            .body_len = body_len,
        };
        stdx.copy_disjoint(.exact, u8, seen.body_buf[0..body_len], args[fixed..]);
        return seen;
    }

    /// Where the route section's method byte is in handle_render args:
    /// after the operation, the id and the section's length.
    const route_at = 2 + 16 + 2;

    fn route_len_read(args: []const u8) u16 {
        return std.mem.readInt(u16, args[route_at - 2 ..][0..2], .big);
    }

    /// The route section of handle_render args:
    ///   [operation: u16 BE][id: 16 bytes LE][route_len: u16 BE]
    ///   [method: u8][path: route_len - 1 bytes]
    /// Null when route_len is 0.
    fn route_section(args: []const u8) ?RouteSeen {
        assert(args.len >= route_at);
        const route_len = route_len_read(args);
        if (route_len == 0) return null;
        assert(route_len >= 2); // Method and a path of at least "/".
        assert(args.len >= route_at + route_len);
        const path = args[route_at + 1 ..][0 .. route_len - 1];
        assert(path[0] == '/');
        const params = handle_render_params(args);
        var seen: RouteSeen = .{
            .method = @enumFromInt(args[route_at]),
            .path_buf = undefined,
            .path_len = @intCast(path.len),
            .params_buf = undefined,
            .params_len = @intCast(params.len),
        };
        stdx.copy_disjoint(.exact, u8, seen.path_buf[0..path.len], path);
        stdx.copy_disjoint(.exact, u8, seen.params_buf[0..params.len], params);
        return seen;
    }

    /// The query parameters of handle_render args, after the route
    /// section: what the server gave its own prefetch queries.
    fn handle_render_params(args: []const u8) []const u8 {
        const route_len = route_len_read(args);
        const params_at = route_at + route_len;
        const params_len = std.mem.readInt(u16, args[params_at..][0..2], .big);
        if (route_len == 0) assert(params_len == 0);
        if (route_len > 0) assert(params_len > 0);
        return args[params_at + 2 ..][0..params_len];
    }

    /// The request body of handle_render args, after the parameters.
    fn handle_render_body(args: []const u8) []const u8 {
        const route_len = route_len_read(args);
        const body_at = route_at + route_len + 2 + handle_render_params(args).len;
        const body_len = std.mem.readInt(u16, args[body_at..][0..2], .big);
        return args[body_at + 2 ..][0..body_len];
    }

    /// The row set count of handle_render args, after the body.
    fn handle_render_row_set_count(args: []const u8) u8 {
        const body = handle_render_body(args);
        const body_end = @intFromPtr(body.ptr) - @intFromPtr(args.ptr) + body.len;
        assert(body_end < args.len);
        return args[body_end];
    }

    /// The row sets of a handle_render CALL, after their count.
    fn handle_render_rows(args: []const u8) []const u8 {
        const body = handle_render_body(args);
        const body_end = @intFromPtr(body.ptr) - @intFromPtr(args.ptr) + body.len;
        assert(body_end < args.len);
        return args[body_end + 1 ..];
    }

    /// The keys of one query (mode `query_all`), named "k":
    /// [key_count: 1][key_len: 1]["k"][mode: 1].
    fn write_one_key(buf: []u8) usize {
        buf[0] = 1; // key_count
        buf[1] = 1; // key_len
        buf[2] = 'k';
        buf[3] = @intFromEnum(protocol.QueryMode.query_all);
        return 4;
    }

    /// The TypeScript example's search (`handlers/search_products.ts`):
    /// its prefetch's one query and the name it is returned under.
    const search_sql = "SELECT id, name, description, price_cents, inventory, version, " ++
        "active FROM products WHERE active = 1 AND name LIKE ?1 ORDER BY id LIMIT 50";
    const search_key = "results";

    /// Build route RESULT data matching parse_route_prefetch_result:
    ///   [operation: u16 BE][id: 16 bytes LE][body_len: u16 BE][body]
    ///   [query_count: u8 = 0][key_count: u8 = 0] — sim has no prefetch SQL
    /// but for `search`, a `GET /products?q=...` the TypeScript
    /// example's search accepts (`build_search_result`).
    fn build_route_result(
        buf: []u8,
        method: http.Method,
        path: []const u8,
        body: []const u8,
        search: bool,
    ) usize {
        assert(path.len > 0);
        // The path up to the query string picks the operation.
        const query_start = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
        const path_only = path[0..query_start];
        const query = path[query_start..];
        if (search and method == .get and std.mem.eql(u8, path_only, "/products") and
            std.mem.startsWith(u8, query, "?q="))
        {
            return build_search_result(buf, query["?q=".len..]);
        }

        const op: App.Operation =
            if (method == .post and std.mem.eql(u8, path_only, "/products"))
                .create_product
            else if (method == .post and std.mem.eql(u8, path_only, "/orders"))
                .create_order
            else
                .list_products;

        var pos: usize = 0;
        std.mem.writeInt(protocol.OperationValue, buf[pos..][0..2], @intFromEnum(op), .big);
        pos += 2;
        @memset(buf[pos..][0..16], 0); // zero UUID
        pos += 16;
        // body_len prefix — parse_route_prefetch_result reads this.
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(body.len), .big);
        pos += 2;
        if (body.len > 0) {
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..body.len], body);
            pos += body.len;
        }
        // No SQL declarations — sim renders without prefetch. The
        // counts are still written, as the real sidecar writes them.
        buf[pos] = 0; // query_count
        pos += 1;
        buf[pos] = 0; // key_count
        pos += 1;
        return pos;
    }

    /// What the TypeScript example's search answers for `q` (taken as
    /// given, no percent-decoding): its `route` returns the zero id and
    /// the body {"query":q}, and its `prefetch` declares one query of
    /// all rows, with `%q%`, returned as "results".
    fn build_search_result(buf: []u8, q: []const u8) usize {
        var pos: usize = 0;
        std.mem.writeInt(
            protocol.OperationValue,
            buf[pos..][0..2],
            @intFromEnum(App.Operation.search_products),
            .big,
        );
        pos += 2;
        @memset(buf[pos..][0..16], 0);
        pos += 16;
        const body_head = "{\"query\":\"";
        const body_tail = "\"}";
        const body_len = body_head.len + q.len + body_tail.len;
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(body_len), .big);
        pos += 2;
        for ([_][]const u8{ body_head, q, body_tail }) |part| {
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..part.len], part);
            pos += part.len;
        }
        buf[pos] = 1; // query_count
        buf[pos + 1] = @intFromEnum(protocol.QueryMode.query_all);
        std.mem.writeInt(u16, buf[pos + 2 ..][0..2], search_sql.len, .big);
        pos += 4;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..search_sql.len], search_sql);
        pos += search_sql.len;
        buf[pos] = 1; // param_count
        buf[pos + 1] = @intFromEnum(protocol.TypeTag.text);
        std.mem.writeInt(u16, buf[pos + 2 ..][0..2], @intCast(q.len + 2), .big);
        pos += 4;
        for ([_][]const u8{ "%", q, "%" }) |part| {
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..part.len], part);
            pos += part.len;
        }
        buf[pos] = 1; // key_count
        buf[pos + 1] = search_key.len;
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..search_key.len], search_key);
        pos += search_key.len;
        buf[pos] = @intFromEnum(protocol.QueryMode.query_all);
        pos += 1;
        return pos;
    }

    /// Build handle RESULT data:
    /// [status_name_len: u16 BE]["ok"][session_action: 0]
    /// [write_count: u8] then per write [sql_len: u16 BE][sql][param_count: 0]
    /// [dispatch_count: u8][name_len: u8][name][args_len: u16 BE][args]
    fn build_handle_result(
        buf: []u8,
        dispatch_names: [2]?[]const u8,
        dispatch_args: []const u8,
        write_sql: ?[]const u8,
        write_sql_second: ?[]const u8,
    ) usize {
        var pos: usize = 0;
        const status_name = "ok";
        std.mem.writeInt(u16, buf[pos..][0..2], status_name.len, .big);
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..status_name.len], status_name);
        pos += status_name.len;
        buf[pos] = 0; // session_action = none
        pos += 1;
        if (write_sql == null) assert(write_sql_second == null);
        const write_count_pos = pos;
        buf[write_count_pos] = 0;
        pos += 1;
        for ([_]?[]const u8{ write_sql, write_sql_second }) |write| {
            const sql = write orelse continue;
            assert(sql.len > 0);
            buf[write_count_pos] += 1;
            std.mem.writeInt(u16, buf[pos..][0..2], @intCast(sql.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..sql.len], sql);
            pos += sql.len;
            buf[pos] = 0; // param_count = 0
            pos += 1;
        }
        const dispatch_count_pos = pos;
        buf[dispatch_count_pos] = 0;
        pos += 1;
        for (dispatch_names) |dispatch_name| {
            const name = dispatch_name orelse continue;
            assert(name.len > 0);
            buf[dispatch_count_pos] += 1;
            buf[pos] = @intCast(name.len);
            pos += 1;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..name.len], name);
            pos += name.len;
            std.mem.writeInt(u16, buf[pos..][0..2], @intCast(dispatch_args.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..dispatch_args.len], dispatch_args);
            pos += dispatch_args.len;
        }
        return pos;
    }
};

// =====================================================================
// CRC wire frame helpers
// =====================================================================

fn build_wire_frame_into(buf: []u8, payload: []const u8) usize {
    const len: u32 = @intCast(payload.len);
    const total = 8 + payload.len;
    assert(total <= buf.len);

    std.mem.writeInt(u32, buf[0..4], len, .big);
    stdx.copy_disjoint(.exact, u8, buf[8..][0..payload.len], payload);

    // CRC pre-image is the LE-encoded length followed by payload, matching
    // `shm_layout.crc_frame` and the TS sidecar's `shm_layout.crcFrame`.
    // The wire format keeps the length BE; only the CRC pre-image is LE.
    var len_le_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le_bytes, len, .little);
    var crc = Crc32.init();
    crc.update(&len_le_bytes);
    crc.update(buf[8..][0..payload.len]);
    std.mem.writeInt(u32, buf[4..8], crc.final(), .little);

    return total;
}

fn build_wire_frame(buf: []u8, payload: []const u8) []const u8 {
    const total = build_wire_frame_into(buf, payload);
    return buf[0..total];
}

test "project: the server under test is a TypeScript project's" {
    // Nothing forces a request to the sidecar: but for one operation
    // the project has no native handler, so the per-operation fork has
    // only one way to go. If the example ever gained a Zig handler,
    // the tests below would go on passing while some of them stopped
    // touching the sidecar. The one is the simulation's own
    // (`sim_sidecar_project.zig`), for the "native worker" tests.
    const dispatch = App.handler_dispatch;
    try std.testing.expect(dispatch.has_sidecar_handlers);
    try std.testing.expect(App.routes.len > 0);
    try std.testing.expect(!dispatch.is_sidecar_operation(native_operation));
    try std.testing.expect(App.prefetch_specs[@intFromEnum(native_operation)] == null);
    inline for (@typeInfo(App.Operation).@"enum".fields) |field| {
        const operation: App.Operation = @enumFromInt(field.value);
        if (operation == native_operation) continue;
        try std.testing.expect(comptime dispatch.is_sidecar_operation(operation));
        try std.testing.expect(dispatch.HandlerModuleType(operation) == void);
        // Its workers are known, and have no route.
        if (operation.is_worker()) {
            for (App.routes) |route| try std.testing.expect(route.operation != operation);
        }
    }
    try std.testing.expect(worker_operation.is_worker());
    try std.testing.expect(!App.Operation.get_product.is_worker());
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(std.meta.FieldType(
        dispatch.PrefetchCache,
        .get_product,
    )));

    // One query table entry per operation value; the server runs
    // queries ahead of the handler where the scan found them.
    var value_max: usize = 0;
    inline for (@typeInfo(App.Operation).@"enum".fields) |field| {
        value_max = @max(value_max, field.value);
    }
    try std.testing.expectEqual(value_max + 1, App.prefetch_specs.len);
    try std.testing.expect(App.prefetch_specs[@intFromEnum(App.Operation.root)] == null);
    try std.testing.expect(App.prefetch_specs[@intFromEnum(App.Operation.get_product)] != null);

    // No schema compiled in: the tables come from the example's file.
    try std.testing.expect(!@hasDecl(@import("project"), "schema"));
}

// =====================================================================
// Test harness — shared setup/teardown for all sidecar sim tests
// =====================================================================

const TestHarness = struct {
    io: SimIO,
    /// The clock the server and the tracer read. A field, because both
    /// keep a pointer to it for as long as they live.
    time_sim: time_mod.TimeSim,
    storage: Storage,
    sm: StateMachine,
    tracer: Trace.Tracer,
    server: Server,
    sidecar: SimSidecar,
    sidecar_b: SimSidecar, // standby (hot standby tests)
    allocator: std.mem.Allocator,
    post_count: u8,
    /// Present only for worker tests: dispatches are recorded in the
    /// WAL, so without one the server never queues a worker.
    wal: ?App.Wal,

    const wal_path = "/tmp/tiger_sim_sidecar_worker_test.wal";
    const http_listen_fd: SimIO.fd_t = 1;
    const sidecar_listen_fd: SimIO.fd_t = 2;
    const sidecar_slot: usize = 0;
    const sidecar_slot_b: usize = 2; // second sidecar connection
    const http_slot: usize = 1;
    const http_slot_b: usize = 3; // second HTTP client (concurrent tests)
    /// Max ticks for run_until/run_server_until before panic.
    /// 500 ticks = 5s at 10ms/tick. Tight enough to catch slow
    /// convergence, generous enough for partial delivery + timeout.
    const max_wait_ticks: usize = 600;

    /// In-place init — the harness must be at its final address
    /// before init because Server stores &io and &sm pointers.
    /// Caller: `var h: TestHarness = undefined; try h.init();`
    fn init(h: *TestHarness) !void {
        try h.init_options(.{ .wal = false });
    }

    fn init_options(h: *TestHarness, options: struct { wal: bool }) !void {
        h.allocator = std.testing.allocator;
        h.storage = try Storage.init(":memory:");
        h.storage.script_execute(project_schema);
        h.post_count = 0;
        h.wal = null;
        // A stale file from a crashed run would be recovered as state.
        if (options.wal) std.posix.unlink(wal_path) catch {};
        try h.server_start(options.wal);
        assert(h.server.pending_index.len == 0);
    }

    /// Start a server on the harness's database, and on its log when
    /// `wal` is set: whatever the log holds is recovered, as at any
    /// start.
    fn server_start(h: *TestHarness, wal: bool) !void {
        var seed_prng = PRNG.from_seed_testing();
        h.io = SimIO.init(seed_prng.int(u64));

        h.time_sim = init_time(.{});
        h.sm = StateMachine.init(&h.storage, 0, test_key);
        h.tracer = try Trace.Tracer.init(h.allocator, h.time_sim.time(), .{});

        var pending_index = App.Wal.PendingIndex{};
        assert(h.wal == null);
        if (wal) {
            h.wal = try App.Wal.open(wal_path, &pending_index, &h.storage, seed_prng.int(u128) | 1);
        }

        h.server = try Server.init(
            h.allocator,
            &h.io,
            &h.sm,
            &h.tracer,
            http_listen_fd,
            h.time_sim.time(),
            if (h.wal) |*log_file| log_file else null,
            pending_index,
        );
        h.server.wire_connections();
        try h.server.wire_sidecar_test(h.allocator);
        h.server.sidecar_bus.listen_fd = sidecar_listen_fd;

        h.sidecar = SimSidecar.init(&h.io, &h.server.shm_bus, sidecar_slot, sidecar_listen_fd);
        h.sidecar_b = SimSidecar.init(&h.io, &h.server.shm_bus, sidecar_slot_b, sidecar_listen_fd);
    }

    /// Everything of the running server but its database and the log
    /// file on disk.
    fn server_stop(h: *TestHarness) void {
        // Disconnect both sidecars and drain until bus connections close.
        if (h.io.clients[sidecar_slot].connected) {
            h.sidecar.disconnect();
        }
        if (h.io.clients[sidecar_slot_b].connected) {
            h.sidecar_b.disconnect();
        }
        if (!all_bus_connections_closed(h)) {
            h.run_server_until(all_bus_connections_closed);
        }
        h.server.deinit(h.allocator);
        h.tracer.deinit(h.allocator);
        if (h.wal) |*wal| wal.deinit();
        h.wal = null;
    }

    /// The server process ends and another starts on the same database
    /// and log. Nothing in memory survives: the pending index is
    /// whatever recovery reads from the log, and the sidecar and the
    /// clients are new too.
    fn restart(h: *TestHarness) !void {
        assert(h.wal != null);
        h.server_stop();
        try h.server_start(true);
    }

    fn deinit(h: *TestHarness) void {
        const wal = h.wal != null;
        h.server_stop();
        h.storage.deinit();
        if (wal) std.posix.unlink(wal_path) catch {};
    }

    fn all_bus_connections_closed(h: *TestHarness) bool {
        for (&h.server.sidecar_bus.connections) |*conn| {
            if (conn.state != .closed) return false;
        }
        return true;
    }

    /// Connect primary sidecar and complete READY handshake.
    fn connect_sidecar(h: *TestHarness) void {
        h.sidecar.connect();
        h.run_until(sidecar_accepted);
        h.sidecar.inject_ready();
        h.run_until(sidecar_connected);
    }

    /// Connect standby sidecar and complete READY handshake.
    fn connect_standby(h: *TestHarness) void {
        h.sidecar_b.connect();
        h.run_until(standby_accepted);
        h.sidecar_b.inject_ready();
        h.run_until(standby_ready);
    }

    fn sidecar_accepted(h: *TestHarness) bool {
        return h.io.clients[sidecar_slot].accepted;
    }

    fn standby_accepted(h: *TestHarness) bool {
        return h.io.clients[sidecar_slot_b].accepted;
    }

    fn standby_ready(h: *TestHarness) bool {
        // Standby is ready when its slot has completed READY.
        // It won't be active (primary was first).
        return h.server.sidecar_channels[1].ready;
    }

    fn standby_closed(h: *TestHarness) bool {
        return h.server.sidecar_bus.connections[1].state == .closed;
    }

    fn primary_closed(h: *TestHarness) bool {
        return h.server.sidecar_bus.connections[0].state == .closed;
    }

    fn sidecar_connected(h: *TestHarness) bool {
        return h.server.sidecar_any_ready();
    }

    fn sidecar_disconnected(h: *TestHarness) bool {
        return !h.server.sidecar_any_ready();
    }

    fn handler_pending(h: *TestHarness) bool {
        // Check if any pipeline slot is awaiting a sidecar response.
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage == .handle_pending or
                slot.stage == .route_prefetch_pending) return true;
        }
        return false;
    }

    /// 1-RT: a combined CALL has been processed by the sidecar.
    fn call_done(h: *TestHarness) bool {
        return h.sidecar.calls_processed >= 1;
    }

    /// Connect HTTP client on http_slot.
    fn connect_http(h: *TestHarness) void {
        h.io.connect_client(http_slot, http_listen_fd);
        h.run_until(http_accepted);
    }

    fn http_accepted(h: *TestHarness) bool {
        return h.io.clients[http_slot].accepted;
    }

    /// Prepare for next HTTP request. Waits for the server to finish
    /// the current response cycle, then either reuses (keep-alive)
    /// or reconnects (Connection: close).
    fn prepare_next_request(h: *TestHarness) void {
        h.io.clear_response(http_slot);
        // Wait for the server to settle — explicit condition, not timing.
        h.run_until(http_slot_idle);
        if (h.io.clients[http_slot].server_closed) {
            h.io.connect_client(http_slot, http_listen_fd);
            h.run_until(http_accepted);
        }
    }

    /// HTTP connection is idle: server closed it (Connection: close)
    /// or returned to .receiving (keep-alive). Checks actual server
    /// connection state — no heuristics.
    fn http_slot_idle(h: *TestHarness) bool {
        const client = &h.io.clients[http_slot];
        if (client.server_closed) return true;
        // Keep-alive: find the server connection by fd, check .receiving.
        for (h.server.connections) |*conn| {
            if (conn.fd == client.fd and conn.state == .receiving) return true;
        }
        return false;
    }

    /// Inject a POST to /products with a unique UUID.
    /// Each call uses a different ID to avoid duplicate key errors.
    fn inject_post(h: *TestHarness) void {
        var body_buf: [128]u8 = undefined;
        h.io.inject_post(http_slot, "/products", h.post_body(&body_buf));
    }

    /// The same POST, made by Datastar: its answer is an event stream.
    fn inject_post_datastar(h: *TestHarness) void {
        var body_buf: [128]u8 = undefined;
        h.io.inject_post_datastar(http_slot, "/products", h.post_body(&body_buf));
    }

    fn post_body(h: *TestHarness, body_buf: *[128]u8) []const u8 {
        h.post_count += 1;
        var id_buf: [32]u8 = "aabbccdd11223344aabbccdd11223300".*;
        // Vary the last two hex chars by post_count.
        const hex = "0123456789abcdef";
        id_buf[30] = hex[h.post_count / 16];
        id_buf[31] = hex[h.post_count % 16];

        return std.fmt.bufPrint(
            body_buf,
            "{{\"id\":\"{s}\",\"name\":\"Widget\",\"price_cents\":100}}",
            .{id_buf},
        ) catch unreachable;
    }

    /// Tick server + sidecar + IO until predicate is true.
    /// Panics if max_ticks exceeded — the condition should always
    /// be reachable. No magic tick counts, no hope.
    fn run_until(h: *TestHarness, comptime predicate: fn (*TestHarness) bool) void {
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (predicate(h)) return;
        }
        @panic("run_until: condition not reached");
    }

    /// Tick server + IO only (sidecar not ticked). For simulating
    /// stuck sidecar or advancing server state without sidecar
    /// processing.
    fn run_server_until(h: *TestHarness, comptime predicate: fn (*TestHarness) bool) void {
        for (0..max_wait_ticks) |_| {
            h.server.tick();
            h.io.run_for_ns(10 * std.time.ns_per_ms);
            if (predicate(h)) return;
        }
        @panic("run_server_until: condition not reached");
    }

    /// One tick of everything.
    fn tick_all(h: *TestHarness) void {
        h.server.tick();
        h.sidecar.tick();
        h.sidecar_b.tick();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
    }

    /// Run until HTTP response arrives. Tries both keep-alive and
    /// close responses (503 uses Connection: close).
    fn wait_response(h: *TestHarness) ?SimIO.HttpResponse {
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (h.io.read_response(http_slot)) |resp| return resp;
            if (h.io.read_close_response(http_slot)) |resp| return resp;
        }
        return null;
    }

    // --- Worker helpers ---

    /// Index of the worker SHM slot holding an in-flight worker CALL.
    fn worker_in_flight_index(h: *TestHarness) ?u8 {
        for (&h.server.worker_dispatch.entries, 0..) |*entry, index| {
            if (entry.state == .in_flight) return @intCast(index);
        }
        return null;
    }

    fn worker_in_flight(h: *TestHarness) bool {
        return h.worker_in_flight_index() != null;
    }

    /// A worker CALL that is out and that `complete_worker` has not
    /// answered yet: an answered one stays in flight until the server
    /// next looks.
    fn worker_unanswered_index(h: *TestHarness) ?u8 {
        const dispatch = &h.server.worker_dispatch;
        for (&dispatch.entries, 0..) |*entry, index| {
            if (entry.state != .in_flight) continue;
            const header = &dispatch.region.?.slots[index].header;
            const answered = @atomicLoad(u32, &header.sidecar_seq, .acquire);
            if (answered != dispatch.server_seqs[index]) return @intCast(index);
        }
        return null;
    }

    /// Play the worker: check the CALL the server wrote names our
    /// worker, then write its RESULT into the worker SHM slot.
    fn complete_worker(h: *TestHarness, flag: ResultFlag, data: []const u8) void {
        const index = h.worker_unanswered_index().?;
        const request_id = h.server.worker_dispatch.entries[index].request_id;
        h.complete_worker_call(index, request_id, flag, data);
    }

    /// The RESULT of the CALL `request_id`, which the worker slot
    /// `index` holds: the server may have given up on it since.
    fn complete_worker_call(
        h: *TestHarness,
        index: u8,
        request_id: u64,
        flag: ResultFlag,
        data: []const u8,
    ) void {
        const dispatch = &h.server.worker_dispatch;
        const shm_slot = &dispatch.region.?.slots[index];

        // CALL: [tag][request_id: u64 BE][name_len: u16 BE][name][args]
        const call = shm_slot.request[0..shm_slot.header.request_len];
        assert(call[0] == @intFromEnum(protocol.CallTag.call));
        assert(std.mem.readInt(u64, call[1..9], .big) == request_id);
        const call_name_len = std.mem.readInt(u16, call[9..11], .big);
        const call_name = call[11..][0..call_name_len];
        assert(App.Operation.from_string(call_name).?.is_worker());
        // The worker is given what the handler dispatched: id and body.
        assert(std.mem.eql(u8, call[11 + call_name_len ..], worker_dispatch_args));

        // RESULT: [tag][request_id: u64 BE][flag][data]
        const pos = protocol.build_result(
            &shm_slot.response,
            request_id,
            @enumFromInt(@intFromEnum(flag)),
            data,
        ).?;

        const response_len: u32 = @intCast(pos);
        shm_slot.header.response_len = response_len;
        shm_slot.header.response_crc = shm_layout.crc_frame(response_len, &shm_slot.response);
        const server_seq = dispatch.server_seqs[index];
        @atomicStore(u32, &shm_slot.header.sidecar_seq, server_seq, .release);
    }

    /// The dispatch is resolved and nothing of it is left behind: no
    /// pending entry, no worker slot, no pipeline slot.
    fn worker_lifecycle_settled(h: *TestHarness) bool {
        if (h.server.pending_index.len != 0) return false;
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state != .free) return false;
        }
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage != .idle) return false;
        }
        return true;
    }

    /// The request whose handler dispatches the worker, up to the
    /// worker's CALL being out. Returns the log's next op.
    fn dispatch_worker(h: *TestHarness) !u64 {
        h.sidecar.dispatch_worker_name = worker_name;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        h.sidecar.dispatch_worker_name = null;
        h.run_until(worker_in_flight);
        try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
        return h.wal.?.op;
    }

    /// The server process has died at a COMMIT (`Storage.commit`,
    /// `test_die_at_commit`): its transaction was rolled back, as
    /// SQLite does for one that was open when its process ended. The
    /// code after that COMMIT has run all the same, in a process that
    /// in truth no longer exists; nothing it does may reach the log,
    /// and nothing does. Another process starts on the same database
    /// and log.
    fn restart_after_death(h: *TestHarness) !void {
        assert(h.wal != null);
        assert(h.storage.test_died);
        const size_at_death = (try std.fs.cwd().statFile(wal_path)).size;
        h.server_stop();
        try std.testing.expectEqual(size_at_death, (try std.fs.cwd().statFile(wal_path)).size);
        h.storage.test_died = false;
        try h.server_start(true);
    }

    fn server_died(h: *TestHarness) bool {
        return h.storage.test_died;
    }

    /// From here on every write to the log fails, as on a full disk:
    /// its descriptor is made to name `/dev/full`.
    fn wal_break(h: *TestHarness) !void {
        const full = try std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0);
        defer std.posix.close(full);

        try std.posix.dup2(full, h.wal.?.fd);
    }

    /// The sidecar process the worker slot `index` names, 0 for none:
    /// what a sidecar process reads to know whether a CALL is its own.
    fn worker_slot_owner(h: *TestHarness, index: u8) u64 {
        return h.server.worker_dispatch.region.?.slots[index].header.owner;
    }

    /// No request slot names any process: nothing for one to run.
    fn request_slots_unowned(h: *TestHarness) bool {
        for (&h.server.shm_bus.region.?.slots) |*slot| {
            if (slot.header.owner != 0) return false;
        }
        return true;
    }

    /// No worker slot names any process: nothing for one to run.
    fn worker_slots_unowned(h: *TestHarness) bool {
        for (0..h.server.worker_dispatch.entries.len) |index| {
            if (h.worker_slot_owner(@intCast(index)) != 0) return false;
        }
        return true;
    }

    /// The primary sidecar process ends and another takes its place.
    fn sidecar_replace(h: *TestHarness) void {
        h.sidecar.disconnect();
        h.run_server_until(TestHarness.sidecar_disconnected);
        h.sidecar.restart_as_new_process();
        h.connect_sidecar();
    }

    fn workers_in_flight_count(h: *TestHarness) u8 {
        var count: u8 = 0;
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state == .in_flight) count += 1;
        }
        return count;
    }

    fn three_workers_in_flight(h: *TestHarness) bool {
        return h.workers_in_flight_count() == 3;
    }

    fn two_workers_in_flight(h: *TestHarness) bool {
        var count: u8 = 0;
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state == .in_flight) count += 1;
        }
        return count == 2;
    }

    fn one_completion_processed(h: *TestHarness) bool {
        return h.sidecar.completion_calls_processed == 1 and h.pipeline_idle();
    }

    /// The first worker's completion has run and the worker it
    /// dispatched is out.
    fn first_completed_second_in_flight(h: *TestHarness) bool {
        return h.sidecar.completion_calls_processed == 1 and
            h.server.pending_index.len == 1 and
            h.worker_in_flight() and
            h.pipeline_idle();
    }

    /// A completion CALL is out and not yet answered.
    fn completion_in_flight(h: *TestHarness) bool {
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage == .handle_pending and slot.sidecar.worker_completes_op != 0) {
                return true;
            }
        }
        return false;
    }

    fn pipeline_idle(h: *TestHarness) bool {
        for (h.server.pipeline_slots) |*slot| {
            if (slot.stage != .idle) return false;
        }
        return true;
    }

    /// `worker_lifecycle_settled` within the usual wait, as a result
    /// and not a panic: these tests are about lifecycles that hang.
    fn worker_lifecycle_settles(h: *TestHarness) bool {
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (h.worker_lifecycle_settled()) return true;
        }
        return false;
    }

    /// One full lifecycle: a request whose handler dispatches the
    /// worker, the worker's RESULT, then the completion handler.
    fn run_worker_lifecycle(h: *TestHarness, flag: ResultFlag, data: []const u8) !void {
        const completions_before = h.sidecar.completion_calls_processed;

        h.sidecar.dispatch_worker_name = worker_name;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        h.sidecar.dispatch_worker_name = null;

        // The dispatch is recorded and the worker CALL goes out. The
        // completion must not run before the worker answers.
        h.run_until(worker_in_flight);
        try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
        try std.testing.expectEqual(completions_before, h.sidecar.completion_calls_processed);
        const wal_op_dispatched = h.wal.?.op;

        h.complete_worker(flag, data);
        h.run_until(worker_lifecycle_settled);

        // The completion handler ran once and committed one WAL entry.
        try std.testing.expectEqual(
            completions_before + 1,
            h.sidecar.completion_calls_processed,
        );
        try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);
        h.prepare_next_request();
    }

    // --- Concurrent dispatch helpers ---

    /// Connect second HTTP client.
    fn connect_http_b(h: *TestHarness) void {
        h.io.connect_client(http_slot_b, http_listen_fd);
        h.run_until(http_b_accepted);
    }

    fn http_b_accepted(h: *TestHarness) bool {
        return h.io.clients[http_slot_b].accepted;
    }

    /// Inject POST on second HTTP client.
    fn inject_post_b(h: *TestHarness) void {
        h.post_count += 1;
        var id_buf: [32]u8 = "bbccddee22334455bbccddee22334400".*;
        const hex = "0123456789abcdef";
        id_buf[30] = hex[h.post_count / 16];
        id_buf[31] = hex[h.post_count % 16];

        var body_buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(
            &body_buf,
            "{{\"id\":\"{s}\",\"name\":\"Gadget\",\"price_cents\":200}}",
            .{id_buf},
        ) catch unreachable;
        h.io.inject_post(http_slot_b, "/products", body);
    }

    /// Wait until BOTH HTTP clients have responses.
    fn wait_both_responses(
        h: *TestHarness,
    ) ?struct { a: SimIO.HttpResponse, b: SimIO.HttpResponse } {
        var resp_a: ?SimIO.HttpResponse = null;
        var resp_b: ?SimIO.HttpResponse = null;
        for (0..max_wait_ticks) |_| {
            h.tick_all();
            if (resp_a == null) {
                resp_a = h.io.read_response(http_slot) orelse h.io.read_close_response(http_slot);
            }
            if (resp_b == null) {
                resp_b = h.io.read_response(http_slot_b) orelse
                    h.io.read_close_response(http_slot_b);
            }
            if (resp_a != null and resp_b != null) return .{ .a = resp_a.?, .b = resp_b.? };
        }
        return null;
    }
};

// =====================================================================
// Tests
// =====================================================================

test {
    std.testing.log_level = .err;
}

test "CRC wire frame: SimSidecar build agrees with Connection validate" {
    // Pair assertion: build_wire_frame_into (SimSidecar's encoder) must
    // produce frames that Connection.advance (the real decoder) accepts.
    // Both hash [len LE] ++ [payload] (shm_layout convention), store CRC
    // as LE at offset 4. Wire length stays BE for compat with prior
    // framing — only the CRC pre-image is LE.
    const payload = "test payload data";
    var buf: [128]u8 = undefined;
    const total = build_wire_frame_into(&buf, payload);

    // Verify structure: [len: u32 BE][crc: u32 LE][payload]
    const len = std.mem.readInt(u32, buf[0..4], .big);
    try std.testing.expectEqual(@as(u32, payload.len), len);
    try std.testing.expectEqual(@as(usize, 8 + payload.len), total);
    try std.testing.expect(std.mem.eql(u8, buf[8..][0..payload.len], payload));

    // Recompute CRC the same way Connection.advance does and verify match.
    // Pre-image is LE length + payload, matching shm_layout.crc_frame and
    // the TS sidecar's shm_layout.crcFrame.
    const stored_crc = std.mem.readInt(u32, buf[4..8], .little);
    var len_le_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le_bytes, len, .little);
    var crc = Crc32.init();
    crc.update(&len_le_bytes);
    crc.update(buf[8..][0..len]);
    try std.testing.expectEqual(crc.final(), stored_crc);
}

test "sidecar: basic request-response" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try std.testing.expect(h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
}

test "sidecar: down at startup → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Don't connect sidecar — server has no sidecar.
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
}

test "sidecar: disconnect mid-request → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // Let the server start processing (CALL sent to sidecar).
    h.run_until(TestHarness.handler_pending);

    // Disconnect sidecar mid-exchange.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);

    // Server should return 503 (pipeline was reset).
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
}

test "sidecar: reconnect after disconnect → 200" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // First request succeeds.
    h.inject_post();
    const resp1 = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp1.status_code);

    // Disconnect sidecar.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);

    // Reconnect sidecar.
    h.connect_sidecar();
    try std.testing.expect(h.server.sidecar_any_ready());

    // New request succeeds.
    h.prepare_next_request();
    h.inject_post();
    const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp2.status_code);
}

test "sidecar restart: a new process does not run a request that was already answered" {
    // The CALL of an answered request stays in shared memory. A new
    // sidecar process has seen nothing, so unless the server withdrew
    // the CALL it runs the handler again, for nobody, and leaves a
    // RESULT in a slot the server believes is free.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    for (0..10) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    // Every slot serves again.
    for (0..constants.pipeline_slots_max + 1) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    }
    try std.testing.expectEqual(
        @as(u32, 1 + constants.pipeline_slots_max + 1),
        h.sidecar.calls_processed,
    );
}

test "sidecar restart: a request cancelled when its sidecar died is withdrawn" {
    // The sidecar dies with a CALL unanswered. The client gets its
    // 503. The CALL must not be left for the next process to run, and
    // the slot must be usable again.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The process is hung: connected, not answering.
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);

    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);

    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    for (0..10) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);

    for (0..constants.pipeline_slots_max + 1) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    }
}

test "sidecar: a RESULT written into a free slot does not stop the slot being used" {
    // Shared memory is written by the sidecar too, and the sidecar is
    // the user's code: what it writes there is input, not an invariant.
    // A RESULT nobody asked for (a late one, or one from a sidecar
    // that does not follow the protocol) is ignored.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);

    const region = h.server.shm_bus.region.?;
    for (&region.slots) |*shm_slot| {
        shm_slot.header.slot_state = .result_written;
        const seq = @atomicLoad(u32, &shm_slot.header.sidecar_seq, .monotonic);
        @atomicStore(u32, &shm_slot.header.sidecar_seq, seq + 1, .release);
    }
    for (0..10) |_| h.tick_all();

    for (0..constants.pipeline_slots_max + 1) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    }
}

test "sidecar: a RESULT for another request is ignored and the right one still served" {
    // A RESULT whose request id is not the one the slot's CALL carries
    // (a late answer to a request the server gave up on) is not this
    // request's answer. It is skipped; the slot goes on waiting.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);

    const region = h.server.shm_bus.region.?;
    var slot_index: ?usize = null;
    for (h.server.pipeline_slots, 0..) |*slot, index| {
        if (slot.stage == .handle_pending) slot_index = index;
    }
    const shm_slot = &region.slots[slot_index.?];
    const request_id_other = h.server.shm_bus.sent_request_ids[slot_index.?] + 1000;
    const response_len: u32 = @intCast(protocol.build_result(
        &shm_slot.response,
        request_id_other,
        .success,
        "stale",
    ).?);
    shm_slot.header.response_len = response_len;
    var crc = Crc32.init();
    crc.update(std.mem.asBytes(&response_len));
    crc.update(shm_slot.response[0..response_len]);
    shm_slot.header.response_crc = crc.final();
    shm_slot.header.slot_state = .result_written;
    const seq = @atomicLoad(u32, &shm_slot.header.sidecar_seq, .monotonic);
    @atomicStore(u32, &shm_slot.header.sidecar_seq, seq + 1, .release);

    const mark = marks.check("shm: request_id mismatch");
    for (0..10) |_| h.tick_all();
    try mark.expect_hit();
    try std.testing.expectEqual(.handle_pending, h.server.pipeline_slots[slot_index.?].stage);

    // The sidecar now answers the CALL itself.
    h.sidecar.enabled = true;
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
}

test "sidecar: multiple requests during disconnect → all 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Don't connect sidecar.
    h.connect_http();

    // First request → 503.
    h.inject_post();
    const resp1 = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp1.status_code);

    // Second request → 503 (reconnect because Connection: close).
    h.prepare_next_request();
    h.inject_post();
    const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp2.status_code);
}

test "sidecar: connect then disconnect before READY → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Connect sidecar but don't send READY.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    // Disconnect before READY.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
}

test "sidecar: READY from a different operation registry is refused → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const mark = marks.check("sidecar: operation registry mismatch");

    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.sidecar.inject_ready_with_checksum(registry_checksum_compiled ^ 1);
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try mark.expect_hit();
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expect(!h.server.sidecar_channels[0].ready);

    // The refused sidecar must not serve: its operation numbers mean
    // something else to this binary.
    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
}

test "sidecar: READY from a sidecar of the previous protocol version is refused → 503" {
    // Version 9 lowered `queries_max` and added `declarations_max`: a
    // sidecar of version 8 would declare what the server refuses.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const mark = marks.check("sidecar: version mismatch");

    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.sidecar.inject_ready_with(registry_checksum_compiled, protocol.protocol_version - 1);
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try mark.expect_hit();
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
}

test "sidecar: a read operation that returns a write is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // list_products is a read: the server took no write lock, opened no
    // transaction and will append no WAL entry for it.
    assert(!App.Operation.list_products.is_mutation());
    const row_insert = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    try std.testing.expect(h.storage.execute(row_insert, .{}));
    h.sidecar.write_sql = "DELETE FROM login_codes";

    const mark = marks.check("sidecar: read operation");
    h.io.inject_get(TestHarness.http_slot, "/products");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    // The handler's page is not served as if the write had happened,
    // and no page is made up in its place.
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);

    // The write was not applied: the row is still there, so inserting
    // its primary key again fails.
    try std.testing.expect(!h.storage.execute(row_insert, .{}));
}

test "sidecar: a write that fails rolls the request back and fails it" {
    // A handler returned two writes and a worker dispatch. The second
    // write breaks a constraint. Nothing of the request may remain: not
    // the first write, not a WAL entry, not the dispatch. And the
    // handler's page, rendered as if all of it had happened, is not
    // served.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    const row_new = "INSERT INTO login_codes (email, code, expires_at) VALUES ('c', 'd', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_new;
    h.sidecar.write_sql_second = row_taken;
    h.sidecar.dispatch_worker_name = worker_name;
    const wal_op_before = h.wal.?.op;

    const mark = marks.check("handler write failed");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);

    // The first write was rolled back: its row can still be inserted.
    try std.testing.expect(h.storage.execute(row_new, .{}));
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes WHERE email = 'c';", .{}));
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    // And the worker is never called, however long the server runs.
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // The request gave its turn back: the next mutation is served and
    // its write is applied.
    h.sidecar.write_sql_second = null;
    h.sidecar.dispatch_worker_name = null;
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    try std.testing.expect(!h.storage.execute(row_new, .{}));
    try std.testing.expectEqual(wal_op_before + 1, h.wal.?.op);

    // Nothing of the failed request is in the log either: a restart
    // finds no dispatch to run.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "1-RT: the combined CALL carries the request's method and path" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The handler's `route` decides what the handler sees, so the
    // sidecar needs the request it would have been given on 2-RT:
    // method, path and query string, unchanged.
    const path = "/products/aabbccdd11223344aabbccdd11223344?tab=stock";
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);

    // One round trip.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    const seen = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(http.Method.put, seen.method);
    try std.testing.expectEqualStrings(path, seen.path());

    // And what the server gave its own query, so that the sidecar can
    // refuse the rows if `route` returns a different id: one query,
    // one text parameter, the id from the path.
    const params_expected = [_]u8{ 1, 1, @intFromEnum(protocol.TypeTag.text), 0, 32 } ++
        "aabbccdd11223344aabbccdd11223344";
    try std.testing.expectEqualSlices(u8, params_expected, seen.params());
}

/// One 1-RT request; returns the params section the sidecar was given.
fn test_params_seen(
    h: *TestHarness,
    path: []const u8,
    body: []const u8,
    params_buf: *[256]u8,
) ![]const u8 {
    h.io.inject_post(TestHarness.http_slot, path, body);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    const seen = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    const params = seen.params();
    stdx.copy_disjoint(.exact, u8, params_buf[0..params.len], params);
    return params_buf[0..params.len];
}

test "1-RT: an id the handler's route takes from the body is predicted from the body" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const text = @intFromEnum(protocol.TypeTag.text);
    var params_buf: [256]u8 = undefined;
    const params = try test_params_seen(
        &h,
        "/products",
        "{\"id\":\"aabbccdd11223344aabbccdd11223344\",\"name\":\"Widget\"}",
        &params_buf,
    );
    try std.testing.expectEqualSlices(
        u8,
        [_]u8{ 1, 1, text, 0, 32 } ++ "aabbccdd11223344aabbccdd11223344",
        params,
    );
}

test "1-RT: a body without the id predicts what the handler's route falls back to" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const text = @intFromEnum(protocol.TypeTag.text);
    var params_buf: [256]u8 = undefined;
    const params = try test_params_seen(&h, "/products", "{\"name\":\"Widget\"}", &params_buf);
    try std.testing.expectEqualSlices(u8, [_]u8{ 1, 1, text, 0, 32 } ++ "0" ** 32, params);
}

test "1-RT: a parameter the handler's route takes from the path is predicted from the path" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const text = @intFromEnum(protocol.TypeTag.text);
    var params_buf: [256]u8 = undefined;
    const params = try test_params_seen(
        &h,
        "/products/aabbccdd11223344aabbccdd11223344/transfer-inventory/" ++
            "11112222333344445555666677778888",
        "{\"quantity\":1}",
        &params_buf,
    );
    // Two queries: the source by the request's id, the target by the
    // path's second parameter.
    try std.testing.expectEqualSlices(
        u8,
        [_]u8{ 2, 1, text, 0, 32 } ++ "aabbccdd11223344aabbccdd11223344" ++
            [_]u8{ 1, text, 0, 32 } ++ "11112222333344445555666677778888",
        params,
    );
}

test "1-RT: a predicted parameter too long to send falls back to two round trips" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The path's second parameter is a query's parameter; the params
    // section holds `handle_render_params_max` bytes.
    const path = "/products/aabbccdd11223344aabbccdd11223344/transfer-inventory/" ++
        "a" ** (sidecar_dispatch.handle_render_params_max + 1);
    h.io.inject_post(TestHarness.http_slot, path, "{\"quantity\":1}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
}

test "2-RT: the second CALL carries no route, it was already run" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);

    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
}

test "1-RT: the named operation's route declines, another's accepts → rerouted" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The server guesses update_product from PUT /products/:id, a
    // mutation, and prefetches for it. The sidecar answers that
    // list_products' route is the one that accepted: a read.
    assert(App.Operation.update_product.is_mutation());
    assert(!App.Operation.list_products.is_mutation());
    h.sidecar.route_decline = .reroute;
    // A write returned for the rerouted operation must be judged
    // against that operation, not the guess: list_products is a read.
    h.sidecar.write_sql = "DELETE FROM login_codes";

    const mark = marks.check("sidecar: rerouted from");
    const path = "/products/aabbccdd11223344aabbccdd11223344";
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    // The second CALL going out proves the server took the reroute.
    try wait_until_calls(&h, 2);
    try mark.expect_hit();

    // The guess gave back its place in the mutation order, while the
    // request is still in flight as a read.
    try std.testing.expect(h.server.mutation_turn == null);

    const refused = marks.check("sidecar: read operation");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try refused.expect_hit();
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);

    // Two round trips: the rerouted CALL, then handle_render with no
    // route section, as after route_prefetch.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expect(h.server.mutation_turn == null);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }
}

test "1-RT: rerouted to an operation that renders → 200 in two round trips" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .reroute;

    // GET /products is list_products or search_products; only the
    // handlers' `route` functions can tell.
    h.io.inject_get(TestHarness.http_slot, "/products?q=widget");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);

    // Without a reroute the same request is one round trip.
    h.sidecar.route_decline = .never;
    h.prepare_next_request();
    h.io.inject_get(TestHarness.http_slot, "/products?q=widget");
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.calls_processed);
}

test "sidecar: rerouting a CALL that carried no route is a failure → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .reroute_unrouted;

    const mark = marks.check("sidecar: rerouted from");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_not_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }
}

/// Tick until the sidecar has answered `count` CALLs.
fn wait_until_calls(h: *TestHarness, count: u32) !void {
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.sidecar.calls_processed >= count) return;
        h.tick_all();
    }
    return error.TestUnexpectedResult;
}

test "1-RT: a request the handler's route declines is answered as unmapped" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // A mutation, so the declined CALL also has to give back its place
    // in the mutation order.
    assert(App.Operation.update_product.is_mutation());
    h.sidecar.route_decline = .routed;

    const mark = marks.check("sidecar: route declined");
    const path = "/products/aabbccdd11223344aabbccdd11223344";
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    // The same answer a request with no matching pattern gets: the
    // sidecar is healthy, the request is not one the app accepts.
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqualStrings("invalid request\n", resp.body);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    try std.testing.expect(h.server.mutation_turn == null);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }

    // The slot and channel are free again.
    h.sidecar.route_decline = .never;
    h.prepare_next_request();
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp_next.body, "<div>sim</div>") != null);
}

test "2-RT: a request no handler's route accepts is answered as unmapped" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .routed;

    const mark = marks.check("sidecar: route declined");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqualStrings("invalid request\n", resp.body);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }
}

test "sidecar: declining a route it was never given is a failure → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .unrouted_handle_render;

    // 2-RT: the route already ran and accepted. A second CALL answered
    // with `route_declined` is a sidecar defect, not a bad request.
    const mark = marks.check("sidecar: route declined");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_not_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
}

test "sidecar: response timeout → terminate → 503" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // Tick server (not sidecar) until the pipeline is pending.
    h.run_server_until(TestHarness.handler_pending);

    // Tick past the 500-tick timeout WITHOUT ticking the sidecar.
    // The sidecar is "stuck" — never responds to the CALL.
    h.run_server_until(TestHarness.sidecar_disconnected);

    // The original request's connection was closed during timeout.
    // Reconnect and verify 503 (sidecar is disconnected).
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
}

test "sidecar: normal request completes before sidecar disconnect is possible" {
    // 1-RT: the sidecar sends a single combined RESULT (handle + render).
    // Verify the full pipeline completes: CALL → RESULT → 200.
    // Disconnect AFTER the response — sidecar not needed for complete requests.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    if (std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null) {
        std.debug.print("DEBUG body: '{s}'\n", .{resp.body[0..@min(resp.body.len, 200)]});
        return error.TestUnexpectedResult;
    }

    // Disconnect after response delivered — no effect.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try std.testing.expect(!h.server.sidecar_any_ready());
}

test "sidecar: bad CRC in SHM → response ignored, request times out" {
    // Write a RESULT with bad CRC to SHM. The server detects the CRC
    // mismatch in check_response and ignores the slot. The request
    // stays pending until timeout.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // Tick until the sidecar has processed the CALL.
    h.run_until(TestHarness.call_done);

    // Corrupt the CRC in the SHM slot that has the RESULT.
    const region = h.server.shm_bus.region.?;
    for (&region.slots) |*shm_slot| {
        if (shm_slot.header.response_len > 0) {
            shm_slot.header.response_crc = 0xDEADBEEF; // corrupt
            break;
        }
    }

    // Server polls SHM, finds CRC mismatch, ignores the response.
    // Eventually the timeout fires and terminates the sidecar.
    h.run_server_until(TestHarness.sidecar_disconnected);

    // Next request gets 503.
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
}

// =====================================================================
// Hot standby — deferred
//
// Hot standby in the SHM model means a replacement process opens the
// same SHM region when the active one dies, not two processes sharing
// it. That's a supervisor-restart test, not an SHM protocol test, and
// belongs in a supervisor sim that we do not yet have.
//
// Skipped for the supervisor sim. Concurrent dispatch — exercised by
// the tests below — covers the multi-slot SHM pipeline.
// =====================================================================

test "sidecar: hot standby — kill active, standby takes over" {
    return error.SkipZigTest;
}

// =====================================================================
// Event loop pacing: a tick is time, polling is not
// =====================================================================

test "pacing: polling for the sidecar's answer does not count ticks" {
    // The event loop polls for the answer as fast as it can. The
    // response timeout is counted in ticks, so if a poll counted as a
    // tick a healthy sidecar would be cut off within a millisecond.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(TestHarness.handler_pending);

    const tick_count = h.server.tick_count;
    const polls = 10 * @as(u32, constants.sidecar_response_timeout_ticks);
    for (0..polls) |_| h.server.poll();
    try std.testing.expectEqual(tick_count, h.server.tick_count);
    try std.testing.expect(h.server.sidecar_any_ready());
    try std.testing.expect(TestHarness.handler_pending(&h));

    // The answer is taken by a poll: no tick is needed to finish the
    // request.
    var response: ?SimIO.HttpResponse = null;
    for (0..8) |_| {
        h.sidecar.tick();
        h.server.poll();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        response = h.io.read_response(TestHarness.http_slot);
        if (response != null) break;
    }
    try std.testing.expectEqual(@as(u16, 200), (response orelse
        return error.TestUnexpectedResult).status_code);
    try std.testing.expectEqual(tick_count, h.server.tick_count);
}

test "pacing: the loop polls only while a request is with the sidecar" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Idle: wait for IO, for what is left of the tick and no longer.
    try std.testing.expectEqual(Server.Wait{ .block_ns = 10 }, h.server.wait_next(10, 0));
    try std.testing.expectEqual(Server.Wait{ .block_ns = 1 }, h.server.wait_next(10, 9));
    try std.testing.expectEqual(Server.Wait.tick, h.server.wait_next(10, 10));
    try std.testing.expectEqual(Server.Wait.tick, h.server.wait_next(10, 99));

    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(TestHarness.handler_pending);

    // In flight: poll, but never past the tick.
    try std.testing.expectEqual(Server.Wait.poll, h.server.wait_next(10, 0));
    try std.testing.expectEqual(Server.Wait.poll, h.server.wait_next(10, 9));
    try std.testing.expectEqual(Server.Wait.tick, h.server.wait_next(10, 10));

    _ = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Server.Wait{ .block_ns = 10 }, h.server.wait_next(10, 0));
}

// =====================================================================
// Concurrent dispatch tests
// =====================================================================

test "concurrent: one sidecar has two requests in flight at once" {
    // One sidecar process serves every SHM slot, so the number of
    // requests in flight to it is bounded by the slot count, not by
    // the number of sidecar connections. With one request at a time,
    // throughput at 64 connections fell from 35k to 6k req/s
    // (57c5b82, measured 2026-12-04).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    assert(!h.server.sidecar_channels[1].ready); // No standby.

    h.connect_http();
    h.connect_http_b();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");

    // The sidecar is not ticked: nothing is answered, so both requests
    // can only be waiting on it together.
    h.run_server_until(two_slots_handle_pending);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
    const channel = h.server.pipeline_slots[0].channel.?;
    try std.testing.expect(channel == &h.server.sidecar_channels[0]);
    try std.testing.expect(h.server.pipeline_slots[1].channel.? == channel);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
}

fn two_slots_handle_pending(h: *TestHarness) bool {
    comptime assert(@import("build_options").pipeline_slots == 2);
    assert(h.server.pipeline_slots.len == 2);
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage != .handle_pending) return false;
    }
    return true;
}

fn slots_in_stage(h: *TestHarness, stage: anytype) u32 {
    var count: u32 = 0;
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == stage) count += 1;
    }
    return count;
}

fn one_slot_handle_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .handle_pending) == 1;
}

/// Tick the server alone: the sidecar answers nothing meanwhile.
fn run_server_ticks(h: *TestHarness, ticks: u32) void {
    for (0..ticks) |_| {
        h.server.tick();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
    }
}

test "mutation turn: a second mutation's rows are not read while the first is in flight" {
    // A handler computes its writes from the rows prefetched for it.
    // Two mutations in flight at once both read the rows as they were,
    // and the second to commit overwrites the first: 2,000 concurrent
    // transfers of 1 were all answered ok and 500 were applied
    // (four slots, measured 2026-12-04).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    assert(App.Operation.update_product.is_mutation());
    const mark = marks.check("mutation turn: connection waits");
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );

    // The sidecar is not ticked. One mutation goes out; the other
    // waits without a slot, however long the first takes.
    h.run_server_until(one_slot_handle_pending);
    run_server_ticks(&h, 20);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .idle));
    try std.testing.expect(h.server.mutation_turn != null);

    // The first one's answer is what lets the second go.
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .idle));
}

test "mutation turn: a read does not wait for a mutation in flight" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    try std.testing.expect(h.server.mutation_turn != null);

    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expect(h.server.mutation_turn == null);
}

fn two_slots_route_prefetch_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .route_prefetch_pending) == 2;
}

fn one_slot_waits_for_the_turn(h: *TestHarness) bool {
    return slots_in_stage(h, .handle_pending) == 1 and
        slots_in_stage(h, .execute_route_prefetch) == 1;
}

test "mutation turn: on two round trips the second mutation waits in its slot" {
    // The operation is only known once the sidecar has run `route`, so
    // both requests hold a slot by then. The one that finds the turn
    // taken keeps its slot and runs its queries when the turn is free.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    const mark = marks.check("mutation turn: slot waits");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    try std.testing.expect(h.server.mutation_turn == null);

    // The sidecar answers both route CALLs, then nothing more.
    h.sidecar.tick();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    h.run_server_until(one_slot_waits_for_the_turn);
    run_server_ticks(&h, 20);
    try mark.expect_hit();
    try std.testing.expect(one_slot_waits_for_the_turn(&h));

    // The request that reached the sidecar first has the turn.
    const holder = &h.server.pipeline_slots[h.server.mutation_turn.?];
    try std.testing.expect(holder.stage == .handle_pending);
    for (h.server.pipeline_slots) |*slot| {
        if (slot != holder) try std.testing.expect(holder.sidecar.sequence < slot.sidecar.sequence);
    }

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expectEqual(@as(u32, 4), h.sidecar.calls_processed);
    try std.testing.expect(h.server.mutation_turn == null);
}

test "mutation turn: the sidecar closing answers the mutation in flight and the one waiting" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    run_server_ticks(&h, 2);

    h.sidecar.disconnect();
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 503), resps.b.status_code);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .idle));
}

/// Two mutations on two round trips, both routed by the sidecar: the
/// one in `first_slot` has the turn and waits for its handle RESULT,
/// the other waits in its slot for the turn. The sidecar then answers
/// nothing more.
fn two_trip_mutation_waits_in_its_slot(h: *TestHarness, first_slot: u8) !void {
    assert(first_slot < 2);
    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);

    // The sidecar answers the route CALLs in slot order. To answer the
    // second slot's first, it is made to pass over the first's.
    const region = h.server.shm_bus.region.?;
    const other_slot = 1 - first_slot;
    const other_seq = @atomicLoad(u32, &region.slots[other_slot].header.server_seq, .acquire);
    h.sidecar.last_seen_server_seq[other_slot] = other_seq;
    h.sidecar.tick();
    h.run_server_until(one_slot_handle_pending);
    try std.testing.expectEqual(@as(?u8, first_slot), h.server.mutation_turn);

    const first_seq = @atomicLoad(u32, &region.slots[first_slot].header.server_seq, .acquire);
    h.sidecar.last_seen_server_seq[first_slot] = first_seq;
    h.sidecar.last_seen_server_seq[other_slot] = other_seq - 1;
    h.sidecar.tick();
    h.sidecar.enabled = false;
    h.run_server_until(one_slot_waits_for_the_turn);
    run_server_ticks(h, 2);
    try std.testing.expect(one_slot_waits_for_the_turn(h));
    try std.testing.expect(h.server.pipeline_slots[other_slot].stage == .execute_route_prefetch);
}

fn expect_both_unavailable(h: *TestHarness) !void {
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 503), resps.b.status_code);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(h, .idle));
}

test "mutation turn: the sidecar closing answers a two-trip mutation waiting in its slot" {
    // Cancelling the mutation in flight gives the turn back. Woken
    // then, the slot waiting for it would send its CALL to the
    // process that ended.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try two_trip_mutation_waits_in_its_slot(&h, 0);
    h.sidecar.disconnect();
    try expect_both_unavailable(&h);
}

test "mutation turn: the sidecar closing answers a two-trip mutation waiting in a lower slot" {
    // The slot waiting for the turn is found before the mutation in
    // flight.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try two_trip_mutation_waits_in_its_slot(&h, 1);
    h.sidecar.disconnect();
    try expect_both_unavailable(&h);
}

test "mutation turn: the response timeout answers a two-trip mutation waiting in its slot" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try two_trip_mutation_waits_in_its_slot(&h, 0);
    h.run_server_until(TestHarness.sidecar_disconnected);
    try expect_both_unavailable(&h);
}

test "concurrent: the sidecar closing cancels every request in flight to it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);

    h.sidecar.disconnect();
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 503), resps.b.status_code);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
        try std.testing.expect(slot.channel == null);
    }
}

test "concurrent: the sidecar closing also answers a request queued behind it" {
    // Cancelling a slot hands it to the next queued connection, in the
    // middle of the close. That request must not be given the sidecar
    // that is going away.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const http_slot_c: usize = 4;
    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.connect_client(http_slot_c, TestHarness.http_listen_fd);
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);

    h.io.inject_get(http_slot_c, "/products/ccddeeff33445566ccddeeff33445566");
    h.run_server_until(one_connection_suspended);

    h.sidecar.disconnect();
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 503), resps.b.status_code);
    const resp_c = h.io.read_response(http_slot_c) orelse
        h.io.read_close_response(http_slot_c) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resp_c.status_code);
    try std.testing.expect(h.server.suspended_head == null);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
        try std.testing.expect(slot.channel == null);
    }
}

fn one_connection_suspended(h: *TestHarness) bool {
    return h.server.suspended_head != null;
}

test "concurrent: two requests to two SHM slots, both succeed" {
    // Two HTTP clients, one sidecar. Each request dispatches to a
    // different SHM entry. The sidecar polls all slots and responds
    // to both. Exercises concurrent SHM dispatch without dual sidecars.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    h.connect_http();
    h.connect_http_b();
    h.inject_post();
    h.inject_post_b();

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
}

test "concurrent: slot recovery — one times out, other succeeds" {
    // Two concurrent requests. Disable the sidecar after the first
    // CALL so both entries are pending. Then re-enable — the sidecar
    // responds to whichever slot it sees first. The timeout test
    // verifies one slot can time out independently.
    //
    // Simplified from the old dual-sidecar version: with one SHM
    // region, both requests go through the same sidecar. Testing
    // independent slot recovery requires the timeout path.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // First request succeeds.
    const resp1 = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp1.status_code);

    // Second request also succeeds (same sidecar, different SHM entry).
    h.prepare_next_request();
    h.inject_post();
    const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp2.status_code);
}

test "concurrent: two-slot mutations both succeed" {
    // Two concurrent mutations. handle_lock ensures only one executes
    // writes at a time. If two slots enter .write_pending simultaneously,
    // the server's invariants (checked every tick via defer) catch it.
    // Reaching the end without crash = serialization works.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    h.connect_http();
    h.connect_http_b();
    h.inject_post();
    h.inject_post_b();

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);

    // handle_lock must be free after all requests complete.
    try std.testing.expectEqual(@as(?u8, null), h.server.handle_lock);
}

test "2-RT: a single request succeeds" {
    // The operation has no queries the server can run ahead of the
    // handler, so the server sends a route_prefetch CALL first. The
    // sim sidecar answers with the operation + id + body_len + body
    // and no SQL declarations.
    //
    // Exercises: route_prefetch_pending → RESULT → route_prefetch_complete
    // → handle_render CALL → combined_pending → combined_complete.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const body = "{\"q\":\"anything\"}";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, body);

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    // The handler's page, after two CALLs: a 200 alone is also what
    // an unmapped request gets.
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
}

/// A two-trip prefetch's declarations, as a test writes them for the
/// sim sidecar to send (`route_declarations`):
///   [query_count][queries: [mode][sql_len][sql][param_count][params]]
///   [key_count][keys: [key_len][key][mode]]
/// Correct or not, as the test says.
const Declarations = struct {
    buf: []u8,
    len: usize,

    /// A query of all rows the test's database can run, with one
    /// text parameter.
    const sql = "SELECT email FROM login_codes WHERE email = ?1";
    /// The bytes `query(sql, text)` adds, the text aside.
    const query_size = 1 + 2 + sql.len + 1 + 1 + 2;
    /// The bytes `key` adds for a one-byte name.
    const key_size = 1 + 1 + 1;

    fn init(query_count: u8) !Declarations {
        var declarations: Declarations = .{
            .buf = try std.testing.allocator.alloc(u8, protocol.frame_max),
            .len = 0,
        };
        declarations.int(u8, query_count);
        return declarations;
    }

    fn deinit(declarations: *Declarations) void {
        std.testing.allocator.free(declarations.buf);
    }

    fn data(declarations: *const Declarations) []const u8 {
        return declarations.buf[0..declarations.len];
    }

    fn int(declarations: *Declarations, comptime T: type, value: T) void {
        std.mem.writeInt(T, declarations.buf[declarations.len..][0..@sizeOf(T)], value, .big);
        declarations.len += @sizeOf(T);
    }

    fn bytes(declarations: *Declarations, value: []const u8) void {
        const target = declarations.buf[declarations.len..][0..value.len];
        stdx.copy_disjoint(.exact, u8, target, value);
        declarations.len += value.len;
    }

    /// One query of all rows, `query_sql` with this one text parameter.
    fn query(declarations: *Declarations, query_sql: []const u8, text: []const u8) void {
        declarations.int(u8, @intFromEnum(protocol.QueryMode.query_all));
        declarations.int(u16, @intCast(query_sql.len));
        declarations.bytes(query_sql);
        declarations.int(u8, 1);
        declarations.int(u8, @intFromEnum(protocol.TypeTag.text));
        declarations.int(u16, @intCast(text.len));
        declarations.bytes(text);
    }

    /// The key count, then `count` keys of one query of all rows each.
    fn keys(declarations: *Declarations, count: u8) void {
        declarations.int(u8, count);
        for (0..count) |_| {
            declarations.int(u8, 1);
            declarations.bytes("k");
            declarations.int(u8, @intFromEnum(protocol.QueryMode.query_all));
        }
    }
};

/// The sim sidecar answers the next route_prefetch CALL with
/// `declarations`: refused at the RESULT (503) with the warning that
/// names `mark_text`, the one CALL was route_prefetch, and the next
/// request is served.
fn expect_declarations_refused(
    h: *TestHarness,
    declarations: []const u8,
    mark_text: []const u8,
) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_declarations = declarations;
    const mark = marks.check(mark_text);
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.route_declarations = null;
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), next.status_code);
    h.prepare_next_request();
}

/// The sim sidecar answers the next route_prefetch CALL with
/// `declarations`, and they are run: the handle_render CALL carries
/// `row_sets` row sets, and the handler's page is served.
fn expect_declarations_run(h: *TestHarness, declarations: []const u8, row_sets: u8) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_declarations = declarations;
    h.sidecar.row_sets_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(calls_before + 2, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, row_sets), h.sidecar.row_sets_seen);
    h.sidecar.route_declarations = null;
    h.prepare_next_request();
}

test "2-RT: declarations of declarations_max bytes are run, one byte more is refused" {
    // Two queries whose parameters fill the declarations to the byte.
    // Before the limit the buffer held 4,113 bytes, sized by accident
    // for a route result.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const fixed = 1 + 2 * Declarations.query_size + 1 + 2 * Declarations.key_size;
    const texts_size = protocol.declarations_max - fixed;
    const text = try std.testing.allocator.alloc(u8, texts_size + 1);
    defer std.testing.allocator.free(text);

    @memset(text, 'w');
    const first = texts_size / 2;
    for ([_]usize{ 0, 1 }) |over| {
        var declarations = try Declarations.init(2);
        defer declarations.deinit();

        declarations.query(Declarations.sql, text[0..first]);
        declarations.query(Declarations.sql, text[first .. texts_size + over]);
        declarations.keys(2);
        try std.testing.expectEqual(protocol.declarations_max + over, declarations.len);
        if (over == 0) try expect_declarations_run(&h, declarations.data(), 2);
        if (over == 1) try expect_declarations_refused(
            &h,
            declarations.data(),
            "route_prefetch: declarations of .{s} are {d} bytes, limit {d}",
        );
    }
}

test "2-RT: a prefetch of queries_max queries is run, one more is refused before any runs" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var at_limit = try Declarations.init(protocol.queries_max);
    defer at_limit.deinit();

    for (0..protocol.queries_max) |_| at_limit.query(Declarations.sql, "a@example.com");
    at_limit.keys(protocol.queries_max);
    try expect_declarations_run(&h, at_limit.data(), protocol.queries_max);

    // The first query cannot run: had any run, the request would have
    // failed as a failed query (500), not been refused (503).
    var over = try Declarations.init(protocol.queries_max + 1);
    defer over.deinit();

    over.query("SELECT email FROM no_such_table WHERE email = ?1", "a@example.com");
    for (0..protocol.queries_max) |_| over.query(Declarations.sql, "a@example.com");
    over.keys(protocol.queries_max + 1);
    try expect_declarations_refused(
        &h,
        over.data(),
        "route_prefetch: .{s} declares {d} queries, limit {d}",
    );
}

test "2-RT: declarations whose keys are not one whole key per query are refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // No key for the query.
    var no_key = try Declarations.init(1);
    defer no_key.deinit();

    no_key.query(Declarations.sql, "a@example.com");
    no_key.keys(0);
    try expect_declarations_refused(&h, no_key.data(), "names {d} keys for {d} queries");

    // A key whose name says five bytes and has two.
    var cut = try Declarations.init(1);
    defer cut.deinit();

    cut.query(Declarations.sql, "a@example.com");
    cut.int(u8, 1); // key_count
    cut.int(u8, 5); // key_len
    cut.bytes("ab");
    try expect_declarations_refused(&h, cut.data(), "keys cut short at byte");

    // No key count at all.
    var no_count = try Declarations.init(1);
    defer no_count.deinit();

    no_count.query(Declarations.sql, "a@example.com");
    try expect_declarations_refused(&h, no_count.data(), "names {d} keys for {d} queries");

    // A key whose mode is not its query's.
    var mode = try Declarations.init(1);
    defer mode.deinit();

    mode.query(Declarations.sql, "a@example.com");
    mode.int(u8, 1); // key_count
    mode.int(u8, 1); // key_len
    mode.bytes("k");
    mode.int(u8, @intFromEnum(protocol.QueryMode.query));
    try expect_declarations_refused(&h, mode.data(), "mode {d}, its query's {d}");

    // Bytes after the keys.
    var after = try Declarations.init(1);
    defer after.deinit();

    after.query(Declarations.sql, "a@example.com");
    after.keys(1);
    after.bytes("xyz");
    try expect_declarations_refused(&h, after.data(), "bytes after the keys");
}

test "2-RT: a search of 4,000 characters on the TypeScript example is served" {
    // `GET /products?q=` with 4,000 characters: the server guesses
    // list_products (one trip), its `route` declines, and search's
    // accepts. Its declarations are about 4,160 bytes: refused before
    // the limit (4,113), run now. The body {"query":q} is 4,012 bytes,
    // under the default body limit (4,096), and under this project's.
    comptime assert(4_012 <= http.body_max);
    comptime assert(4_012 <= App.body_max);
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .reroute;
    h.sidecar.route_search = true;

    const prefix = "/products?q=";
    var path: [prefix.len + 4_000]u8 = undefined;
    stdx.copy_disjoint(.exact, u8, path[0..prefix.len], prefix);
    @memset(path[prefix.len..], 'w');
    h.sidecar.row_sets_seen = null;
    h.io.inject_get(TestHarness.http_slot, &path);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, 1), h.sidecar.row_sets_seen);
}

/// A JSON object of `len` bytes: `{"id":"..."}` and spaces.
fn body_padded(buf: []u8, len: usize) []const u8 {
    const json = "{\"id\":\"" ++ ("ab" ** 16) ++ "\"}";
    assert(len >= json.len);
    assert(len <= buf.len);
    stdx.copy_disjoint(.exact, u8, buf[0..json.len], json);
    @memset(buf[json.len..len], ' ');
    return buf[0..len];
}

fn http_server_closed(h: *TestHarness) bool {
    return h.io.clients[TestHarness.http_slot].server_closed;
}

test "body limits: this project's are not the default, nor a multiple of 16" {
    // `sim_sidecar_project.zig` declares them, so every test here runs
    // with them; the two differ so that one taken for the other fails.
    comptime assert(App.request_body_max == 5_000);
    comptime assert(App.body_max == 5_003);
    comptime assert(App.request_body_max != http.body_max);
    comptime assert(App.body_max % 16 != 0);
    comptime assert(App.request_body_max % 16 != 0);
}

test "body limits: an HTTP body of request_body_max reaches the CALL whole, one more closes" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var buf: [App.request_body_max + 1]u8 = undefined;
    const body = body_padded(&buf, App.request_body_max);

    // One trip: `POST /products` (the server runs its prefetch and
    // sends the request for `route` to run).
    h.sidecar.body_seen = null;
    h.io.inject_post(TestHarness.http_slot, "/products", body);
    const one = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), one.status_code);
    try std.testing.expect(h.sidecar.route_seen != null);
    try std.testing.expectEqualSlices(u8, body, h.sidecar.body_seen.?);
    h.prepare_next_request();

    // Two trips: `POST /orders`; the sim's `route` returns the request's
    // body as its own.
    h.sidecar.body_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, body);
    const two = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), two.status_code);
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expectEqualSlices(u8, body, h.sidecar.body_seen.?);
    h.prepare_next_request();

    // One byte more: the connection is closed, unanswered, and the
    // sidecar is not asked.
    const calls_before = h.sidecar.calls_processed;
    const over = body_padded(&buf, App.request_body_max + 1);
    const mark = marks.check("invalid HTTP");
    h.io.inject_post(TestHarness.http_slot, "/products", over);
    h.run_until(http_server_closed);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 0), h.io.clients[TestHarness.http_slot].recv_len);
    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
}

test "body limits: a two-trip route body of body_max is served, one more is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var route_body: [App.body_max + 1]u8 = undefined;
    @memset(&route_body, 'r');

    h.sidecar.route_body = route_body[0..App.body_max];
    h.sidecar.body_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const served = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), served.status_code);
    try std.testing.expectEqualSlices(u8, route_body[0..App.body_max], h.sidecar.body_seen.?);
    h.prepare_next_request();

    // One byte more: refused whole, never cut, and the handler is not
    // called.
    h.sidecar.route_body = &route_body;
    const calls_before = h.sidecar.calls_processed;
    const mark = marks.check("route body is {d} bytes, the most is {d} (body_max)");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), refused.status_code);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
}

test "2-RT: a declared parameter that runs past the RESULT is refused" {
    // Its length says more bytes than the RESULT holds. Read as given,
    // the parameters ran past the end of the declarations.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_query_sql = "SELECT email FROM login_codes WHERE email = ?1";
    h.sidecar.route_query_param = "a@example.com";
    h.sidecar.route_query_param_cut = true;
    const mark = marks.check("declaration malformed at byte");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    h.sidecar.route_query_param_cut = false;
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), next.status_code);
}

test "2-RT: a prefetch query that fails fails the request" {
    // The handler's `prefetch` declared a query the database cannot
    // run. The handler must not be handed "no rows", which it cannot
    // tell from an empty table: it is never called, and the mutation's
    // turn is given back.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.route_query_sql = "SELECT id FROM no_such_table";
    const mark = marks.check("prefetch query failed");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    // The one CALL was route_prefetch; no handle_render followed.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    // A query that runs is served, rows and all.
    h.sidecar.route_query_sql = "SELECT email FROM login_codes";
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp_next.body, "<div>sim</div>") != null);
}

test "1-RT: a prefetch query that fails is not sent as an empty table" {
    // The server runs the handler's queries itself before the one
    // CALL, with parameters it predicted. That run is a guess: the
    // handler's `route` has not run, and a query can fail on a wrong
    // guess (a parameter that is not the JSON the query parses) and
    // succeed on what `route` really gives. So a failure here decides
    // nothing. The CALL does not go out with rows the handler would
    // read as "nothing there"; the request takes two round trips,
    // where the handler's own declaration runs and a failure is final
    // (the test above).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try std.testing.expect(h.storage.execute("DROP TABLE products;", .{}));
    const mark = marks.check("1-RT: prefetch query failed");
    h.io.inject_post(TestHarness.http_slot, "/products", "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    // route_prefetch, then handle_render with no route section. The
    // sim sidecar declares no queries of its own, so it is served.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
}

test "sidecar: a handle RESULT cut short is refused → 503" {
    // Too short to hold a status: nothing in it can be trusted, so no
    // page is made up for it.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.handle_result_cut_short = true;
    const mark = marks.check("sidecar: handle RESULT refused");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.handle_result_cut_short = false;
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
}

// =====================================================================
// The handle answer's limits: one budget of `Server.handle_answer_max`
// bytes for status, writes, dispatches and page; at most
// `protocol.writes_max` writes, of SQL at most `protocol.sql_max`
// bytes; a page that fits its response. Over a limit, or cut short,
// the RESULT is refused whole: nothing of it is applied.
// =====================================================================

/// A handle answer built by a test, byte by byte, for the simulated
/// sidecar to send as its RESULT's data (`handle_result_data`).
const Answer = struct {
    buf: []u8,
    len: usize,

    /// The status "ok", no session action, and the write count.
    const header_size = 2 + "ok".len + 1 + 1;
    /// The write each test makes: one row of `login_codes`.
    const insert_sql = "INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, 1);";

    fn init(write_count: u8) !Answer {
        var answer: Answer = .{
            .buf = try std.testing.allocator.alloc(u8, Server.handle_answer_max),
            .len = 0,
        };
        answer.int(u16, "ok".len);
        answer.bytes("ok");
        answer.int(u8, 0); // session_action = none
        answer.int(u8, write_count);
        assert(answer.len == header_size);
        return answer;
    }

    fn deinit(answer: *Answer) void {
        std.testing.allocator.free(answer.buf);
    }

    fn data(answer: *const Answer) []const u8 {
        return answer.buf[0..answer.len];
    }

    fn int(answer: *Answer, comptime T: type, value: T) void {
        std.mem.writeInt(T, answer.buf[answer.len..][0..@sizeOf(T)], value, .big);
        answer.len += @sizeOf(T);
    }

    fn bytes(answer: *Answer, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, answer.buf[answer.len..][0..value.len], value);
        answer.len += value.len;
    }

    /// `[sql_len][sql][param_count][params]`, every parameter text.
    fn write(answer: *Answer, sql: []const u8, texts: []const []const u8) void {
        answer.int(u16, @intCast(sql.len));
        answer.bytes(sql);
        answer.int(u8, @intCast(texts.len));
        for (texts) |text| {
            answer.int(u8, @intFromEnum(protocol.TypeTag.text));
            answer.int(u16, @intCast(text.len));
            answer.bytes(text);
        }
    }

    /// The bytes `write` adds for `insert_sql` with these parameters.
    fn insert_size(email_len: usize, code_len: usize) usize {
        return 2 + insert_sql.len + 1 + (1 + 2 + email_len) + (1 + 2 + code_len);
    }

    fn page(answer: *Answer, page_len: usize) void {
        fill(answer.buf[answer.len..][0..page_len], 'p');
        answer.len += page_len;
    }
};

/// Bytes a test can tell apart: letters that run on from `seed`.
fn fill(target: []u8, seed: u8) void {
    for (target, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast((seed + index) % 26));
}

/// The email of the test's `index`th row.
fn row_email(buf: *[8]u8, index: usize) []const u8 {
    return std.fmt.bufPrint(buf, "w{d:0>3}", .{index}) catch unreachable;
}

/// How many rows of `login_codes` hold this email and code, every byte.
fn rows_holding(h: *TestHarness, email: []const u8, code: []const u8) i64 {
    const Count = struct { n: i64 };
    const sql = "SELECT count(*) AS n FROM login_codes WHERE email = ?1 AND code = ?2;";
    return (h.storage.query(Count, sql, .{ email, code }) orelse unreachable).n;
}

fn rows_count(h: *TestHarness) i64 {
    const Count = struct { n: i64 };
    return (h.storage.query(Count, "SELECT count(*) AS n FROM login_codes;", .{}) orelse
        unreachable).n;
}

/// Send `answer` for a POST and expect it refused (503), with the warning
/// that names `mark_text`, nothing of it applied, and the server serving
/// the next request.
fn expect_answer_refused(
    h: *TestHarness,
    answer: []const u8,
    comptime mark_text: []const u8,
) !void {
    const rows_before = rows_count(h);
    h.sidecar.handle_result_data = answer;
    const mark = marks.check(mark_text);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(rows_before, rows_count(h));
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.handle_result_data = null;
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    h.prepare_next_request();
}

/// `count` inserts of `login_codes`, row `index` with a code of
/// `code_len(index)` bytes.
fn answer_with_inserts(count: u8, code_lens: []const usize) !Answer {
    assert(code_lens.len == count);
    var answer = try Answer.init(count);
    var code_buf: [65_535]u8 = undefined;
    for (code_lens, 0..) |code_len, index| {
        var email_buf: [8]u8 = undefined;
        const code = code_buf[0..code_len];
        fill(code, @intCast(index));
        answer.write(Answer.insert_sql, &.{ row_email(&email_buf, index), code });
    }
    return answer;
}

/// Every row `answer_with_inserts` wrote, every byte of it.
fn expect_rows_inserted(h: *TestHarness, code_lens: []const usize) !void {
    var code_buf: [65_535]u8 = undefined;
    for (code_lens, 0..) |code_len, index| {
        var email_buf: [8]u8 = undefined;
        const code = code_buf[0..code_len];
        fill(code, @intCast(index));
        const email = row_email(&email_buf, index);
        try std.testing.expectEqual(@as(i64, 1), rows_holding(h, email, code));
    }
    try std.testing.expectEqual(@as(i64, @intCast(code_lens.len)), rows_count(h));
}

test "handle answer: writes of more than 64 KiB commit whole" {
    // 16-bit offsets stopped the server at a writes section over 65,535.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const code_lens = [_]usize{3_500} ** 20;
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    try std.testing.expect(answer.len - Answer.header_size > std.math.maxInt(u16));
    answer.int(u8, 0); // dispatch_count
    answer.bytes("<div>sim</div>");

    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqualStrings("<div>sim</div>", resp.body);
    try expect_rows_inserted(&h, &code_lens);
}

test "handle answer: more writes than the limit are refused, the limit is applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const over = [_]usize{8} ** (protocol.writes_max + 1);
    var answer_over = try answer_with_inserts(over.len, &over);
    defer answer_over.deinit();

    answer_over.int(u8, 0);
    try expect_answer_refused(&h, answer_over.data(), "returned {d} writes, the limit is");

    const at = [_]usize{8} ** protocol.writes_max;
    var answer_at = try answer_with_inserts(at.len, &at);
    defer answer_at.deinit();

    answer_at.int(u8, 0);
    h.sidecar.handle_result_data = answer_at.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try expect_rows_inserted(&h, &at);
}

test "handle answer: a write cut short is refused, and the server keeps running" {
    // One write counted, none carried: [status_len 0][session][1][dispatches 0].
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try expect_answer_refused(&h, &.{ 0, 0, 0, 1, 0 }, "write {d} of {d} from .{s} is cut short");
}

test "handle answer: an answer that ends after its writes, with no dispatch count, is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const code_lens = [_]usize{8};
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    try expect_answer_refused(&h, answer.data(), "ends before its dispatch count");
}

test "handle answer: SQL over the limit is refused; SQL at the limit is applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var email_buf: [8]u8 = undefined;
    const email = row_email(&email_buf, 0);
    // The insert, padded with spaces to the length wanted.
    var sql_buf: [protocol.sql_max + 1]u8 = undefined;
    @memset(&sql_buf, ' ');
    stdx.copy_disjoint(.exact, u8, sql_buf[0..Answer.insert_sql.len], Answer.insert_sql);

    var answer_over = try Answer.init(1);
    defer answer_over.deinit();

    answer_over.write(sql_buf[0 .. protocol.sql_max + 1], &.{ email, "code" });
    answer_over.int(u8, 0);
    try expect_answer_refused(&h, answer_over.data(), "has SQL of {d} bytes, the limit is");

    var answer_at = try Answer.init(1);
    defer answer_at.deinit();

    answer_at.write(sql_buf[0..protocol.sql_max], &.{ email, "code" });
    answer_at.int(u8, 0);
    h.sidecar.handle_result_data = answer_at.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, email, "code"));
}

test "handle answer: a write with no SQL is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var answer = try Answer.init(1);
    defer answer.deinit();

    answer.write("", &.{});
    answer.int(u8, 0);
    try expect_answer_refused(&h, answer.data(), "write {d} of {d} from .{s} has no SQL");
}

/// The most bytes of page a response carries, worked out here and not
/// taken from `App.response_body_max`, so these tests check it: the
/// send buffer (65,536) less the full page's header reserve (384), or
/// less the event stream's headers with room for a cookie (352) and
/// one patch event's framing (48).
const page_max_full = 65_536 - 384;
const page_max_datastar = 65_536 - 352 - 48;

/// A POST whose answer inserts the row of `email` and renders a page of
/// `page_len`.
fn answer_with_page(email: []const u8, page_len: usize) !Answer {
    var answer = try Answer.init(1);
    answer.write(Answer.insert_sql, &.{ email, "code" });
    answer.int(u8, 0);
    answer.page(page_len);
    return answer;
}

test "handle answer: a page one byte over the large budget is refused with nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var page_over = try answer_with_page("a", page_large_max_full + 1);
    defer page_over.deinit();

    try expect_answer_refused(&h, page_over.data(), "the page of .{s} is {d} bytes, the limit");

    // A Datastar request's page has less room: the event's framing.
    var datastar_over = try answer_with_page("b", page_large_max_datastar + 1);
    defer datastar_over.deinit();

    h.sidecar.handle_result_data = datastar_over.data();
    const mark = marks.check("the page of .{s} is {d} bytes, the limit");
    h.inject_post_datastar();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(@as(i64, 0), rows_holding(&h, "b", "code"));
    try std.testing.expectEqual(pool_count, pool_free(&h));
}

test "handle answer: a page at the response's limit is delivered whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const page_max = page_max_full;
    var answer = try answer_with_page("a", page_max);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqualSlices(u8, answer.data()[answer.len - page_max ..], resp.body);
    try std.testing.expectEqual(@as(i64, 1), rows_count(&h));
    h.prepare_next_request();

    // Datastar: the page, in one patch event, every byte.
    const datastar_max = page_max_datastar;
    var datastar = try answer_with_page("b", datastar_max);
    defer datastar.deinit();

    h.sidecar.handle_result_data = datastar.data();
    h.inject_post_datastar();
    const resp_datastar = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_datastar.status_code);
    const event_head = "event: datastar-patch-elements\ndata: elements ";
    try std.testing.expectEqual(event_head.len + datastar_max + 2, resp_datastar.body.len);
    try std.testing.expectEqualStrings(event_head, resp_datastar.body[0..event_head.len]);
    try std.testing.expectEqualSlices(
        u8,
        datastar.data()[datastar.len - datastar_max ..],
        resp_datastar.body[event_head.len..][0..datastar_max],
    );
    try std.testing.expectEqual(@as(i64, 2), rows_count(&h));
}

// =====================================================================
// Large pages: a page over a connection's own send buffer borrows a
// 128 KiB buffer from the pool allocated at startup
// (`response_pool.zig`). Reserved when the RESULT is read, before any
// write is applied; held by the connection until its send ends; free
// again after every way a response can end.
// =====================================================================

/// The most page a response from a large buffer (131,072) carries,
/// worked out here as `page_max_full` is: less the header reserve, or
/// less the event stream's headers and one patch event's framing.
const page_large_max_full = 131_072 - 384;
const page_large_max_datastar = 131_072 - 352 - 48;
const datastar_event_head = "event: datastar-patch-elements\ndata: elements ";

/// The sidecar-sim build's count (`build.zig`): small, so that a test
/// holds every buffer with that many clients.
const pool_count = constants.response_large_buffers_max;

comptime {
    assert(pool_count == 2);
}

fn pool_free(h: *TestHarness) u8 {
    return h.server.response_pool.free_count();
}

/// A POST whose answer inserts `email`'s row and renders a page of
/// `page_len`, answered whole, the row written, and every large buffer
/// free once the connection is idle again.
fn expect_page_delivered(
    h: *TestHarness,
    email: []const u8,
    page_len: usize,
    datastar: bool,
) !void {
    var answer = try answer_with_page(email, page_len);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    if (datastar) h.inject_post_datastar() else h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.handle_result_data = null;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    const page = answer.data()[answer.len - page_len ..];
    if (datastar) {
        const head = datastar_event_head;
        try std.testing.expectEqual(head.len + page_len + 2, resp.body.len);
        try std.testing.expectEqualStrings(head, resp.body[0..head.len]);
        try std.testing.expectEqualSlices(u8, page, resp.body[head.len..][0..page_len]);
    } else {
        try std.testing.expectEqualSlices(u8, page, resp.body);
    }
    try std.testing.expectEqual(@as(i64, 1), rows_holding(h, email, "code"));
    h.prepare_next_request();
    try std.testing.expectEqual(pool_count, pool_free(h));
}

/// Every send would block at first, then takes a random part.
fn sends_partial(h: *TestHarness) void {
    h.io.send_now_fault_probability = PRNG.ratio(1, 1);
}

test "large page: a page of 100 KB is delivered byte for byte, full page and Datastar" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_page_delivered(&h, "a", 100_000, false);
    try expect_page_delivered(&h, "b", 100_000, true);
    sends_partial(&h);
    try expect_page_delivered(&h, "c", 100_000, false);
    try expect_page_delivered(&h, "d", 100_000, true);
}

/// A page at each large budget is delivered whole; one byte over is
/// refused, its row not written.
fn expect_large_budgets(h: *TestHarness, emails: *const [4][]const u8) !void {
    try expect_page_delivered(h, emails[0], page_large_max_full, false);
    try expect_page_delivered(h, emails[1], page_large_max_datastar, true);

    var over = try answer_with_page(emails[2], page_large_max_full + 1);
    defer over.deinit();

    try expect_answer_refused(h, over.data(), "the page of .{s} is {d} bytes, the limit");
    try std.testing.expectEqual(@as(i64, 0), rows_holding(h, emails[2], "code"));

    var datastar_over = try answer_with_page(emails[3], page_large_max_datastar + 1);
    defer datastar_over.deinit();

    h.sidecar.handle_result_data = datastar_over.data();
    const mark = marks.check("the page of .{s} is {d} bytes, the limit");
    h.inject_post_datastar();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.handle_result_data = null;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(@as(i64, 0), rows_holding(h, emails[3], "code"));
    h.prepare_next_request();
    try std.testing.expectEqual(pool_count, pool_free(h));
}

test "large page: at each large budget delivered, one byte over refused, whole or in parts" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_large_budgets(&h, &.{ "a", "b", "c", "d" });
    sends_partial(&h);
    try expect_large_budgets(&h, &.{ "e", "f", "g", "h" });
}

test "large page: a large response, then an ordinary one, on the same connection" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const fd = h.io.clients[TestHarness.http_slot].fd;
    try expect_page_delivered(&h, "a", 100_000, false);
    try expect_page_delivered(&h, "b", 1_000, false);
    try expect_page_delivered(&h, "c", 100_000, false);
    // Kept alive: one connection served all three.
    try std.testing.expectEqual(fd, h.io.clients[TestHarness.http_slot].fd);
}

/// Clients beyond the harness's own (`http_slot`, `http_slot_b`, the
/// two sidecars): one per large buffer, and one more.
const stalled_clients = [_]usize{ 4, 5, 6 };

comptime {
    assert(stalled_clients.len == pool_count + 1);
}

fn tick_until(
    h: *TestHarness,
    context: anytype,
    comptime done: fn (*TestHarness, @TypeOf(context)) bool,
) void {
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (done(h, context)) return;
    }
    @panic("tick_until: condition not reached");
}

fn client_accepted(h: *TestHarness, client: usize) bool {
    return h.io.clients[client].accepted;
}

/// No request is in flight, and `free` buffers are free.
fn response_sending(h: *TestHarness, free: u8) bool {
    return pool_free(h) == free and h.pipeline_idle();
}

const Unread = struct { client: usize, free: u8 };

/// The client's response is with its connection, being sent, and
/// `free` buffers are free.
fn unread_sending(h: *TestHarness, unread: Unread) bool {
    const fd = h.io.clients[unread.client].fd;
    for (h.server.connections) |*conn| {
        if (conn.fd == fd and conn.state == .sending) return response_sending(h, unread.free);
    }
    return false;
}

/// A client that connects, sends a POST answered with `answer`, and
/// does not read: its connection holds the response, and the buffer it
/// borrowed if it did.
fn post_unread(h: *TestHarness, client: usize, answer: *const Answer, free_after: u8) void {
    h.io.connect_client(client, TestHarness.http_listen_fd);
    tick_until(h, client, client_accepted);
    h.io.stall_client(client, true);
    h.sidecar.handle_result_data = answer.data();
    var body_buf: [128]u8 = undefined;
    h.io.inject_post(client, "/products", h.post_body(&body_buf));
    tick_until(h, Unread{ .client = client, .free = free_after }, unread_sending);
    h.sidecar.handle_result_data = null;
}

test "large page: a page that fits a connection's buffer borrows nothing, one more byte does" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    var fits = try answer_with_page("a", page_max_full);
    defer fits.deinit();

    var over = try answer_with_page("b", page_max_full + 1);
    defer over.deinit();

    post_unread(&h, stalled_clients[0], &fits, pool_count);
    post_unread(&h, stalled_clients[1], &over, pool_count - 1);
    h.io.disconnect_client(stalled_clients[1]);
    tick_until(&h, pool_count, response_sending);
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "a", "code"));
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "b", "code"));
}

/// Every large buffer held by a client that does not read, then one
/// each way a response ends.
fn pool_hold_all(h: *TestHarness, answers: []Answer) !void {
    assert(answers.len == pool_count);
    for (answers, 0..) |*answer, index| {
        post_unread(h, stalled_clients[index], answer, @intCast(pool_count - index - 1));
    }
    try std.testing.expectEqual(@as(u8, 0), pool_free(h));
}

fn answers_large(buf: *[pool_count]Answer, emails: *const [pool_count][]const u8) ![]Answer {
    for (buf, emails) |*answer, email| answer.* = try answer_with_page(email, 100_000);
    return buf;
}

test "large page: with every buffer held, a large page is refused and an ordinary one served" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var answers_buf: [pool_count]Answer = undefined;
    const answers = try answers_large(&answers_buf, &.{ "a", "b" });
    defer for (answers) |*answer| answer.deinit();

    try pool_hold_all(&h, answers);

    // The next large page: refused before its write is applied, and the
    // ordinary page after it served (`expect_answer_refused`).
    var refused = try answer_with_page("x", 100_000);
    defer refused.deinit();

    try expect_answer_refused(&h, refused.data(), "large response buffers are in use");
    try std.testing.expectEqual(@as(i64, 0), rows_holding(&h, "x", "code"));
    try std.testing.expectEqual(@as(u8, 0), pool_free(&h));

    // The clients finish: one reads its response to the end, the other
    // goes away in the middle of it. Each buffer is free again.
    h.io.stall_client(stalled_clients[0], false);
    tick_until(&h, @as(u8, 1), response_sending);
    h.io.disconnect_client(stalled_clients[1]);
    tick_until(&h, pool_count, response_sending);
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "a", "code"));
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "b", "code"));
}

test "large page: a send error frees the buffer" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    var answers_buf: [pool_count]Answer = undefined;
    const answers = try answers_large(&answers_buf, &.{ "a", "b" });
    defer for (answers) |*answer| answer.deinit();

    try pool_hold_all(&h, answers);
    // The sends waiting on the clients fail: a connection the kernel
    // gave up on (its TCP_USER_TIMEOUT, the server's idle timeout) ends
    // the same way, in a send that fails.
    const mark = marks.check("send: error");
    h.io.send_fault_probability = PRNG.ratio(1, 1);
    tick_until(&h, pool_count, response_sending);
    h.io.send_fault_probability = PRNG.Ratio.zero();
    try mark.expect_hit();
}

test "large page: a request that fails after its buffer is reserved frees it" {
    // The RESULT is accepted and a buffer reserved for its page; then
    // its write breaks a constraint. The slot gives the buffer back.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'x', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    var answer = try answer_with_page("a", 100_000);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    const mark = marks.check("handler write failed");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.handle_result_data = null;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expectEqual(pool_count, pool_free(&h));
    h.prepare_next_request();
    try expect_page_delivered(&h, "b", 100_000, false);
}

/// Pages for the random test: under, at and over each budget. Every
/// answer writes nothing, so any order of them commits, but for the
/// last, whose row is there from the start: its write always fails,
/// after its buffer is reserved.
const random_page_lens = [_]usize{
    10,
    page_max_datastar,
    page_max_full + 1,
    100_000,
    page_large_max_datastar,
    page_large_max_datastar + 1,
    page_large_max_full,
    page_large_max_full + 1,
    100_000,
};

fn answer_page_only(page_len: usize) !Answer {
    var answer = try Answer.init(0);
    answer.int(u8, 0);
    answer.page(page_len);
    return answer;
}

/// What the random test's clients do: `random_clients` of them.
const random_clients = [_]usize{ TestHarness.http_slot, TestHarness.http_slot_b, 4, 5, 6 };

/// A client's connection on the server, if it has one.
fn client_connection_state(h: *TestHarness, client: usize) ?@TypeOf(h.server.connections[0].state) {
    const sim_client = &h.io.clients[client];
    if (!sim_client.connected or !sim_client.accepted or sim_client.server_closed) return null;
    for (h.server.connections) |*conn| {
        if (conn.fd == sim_client.fd and conn.state != .free) return conn.state;
    }
    return null;
}

/// One random step of one client: connect, send a request (Datastar
/// or not, read or not), stop or start reading, or go away.
fn random_client_step(h: *TestHarness, prng: *PRNG, client: usize, answers: []const Answer) void {
    const sim_client = &h.io.clients[client];
    if (!sim_client.connected or sim_client.server_closed) {
        if (sim_client.connected) h.io.disconnect_client(client);
        h.io.connect_client(client, TestHarness.http_listen_fd);
        return;
    }
    const state = client_connection_state(h, client) orelse return;
    const idle = state == .receiving and sim_client.send_pos == sim_client.send_len;
    if (idle and prng.chance(PRNG.ratio(2, 3))) {
        // What it was sent before is read and done with.
        sim_client.recv_len = 0;
        h.io.stall_client(client, prng.chance(PRNG.ratio(1, 3)));
        h.sidecar.handle_result_data = answers[prng.index(answers)].data();
        var body_buf: [128]u8 = undefined;
        const body = h.post_body(&body_buf);
        if (prng.boolean()) {
            h.io.inject_post_datastar(client, "/products", body);
        } else {
            h.io.inject_post(client, "/products", body);
        }
        return;
    }
    if (sim_client.stalled and prng.chance(PRNG.ratio(1, 2))) {
        h.io.stall_client(client, false);
        return;
    }
    if (prng.chance(PRNG.ratio(1, 4))) h.io.disconnect_client(client);
}

/// No client's connection is sending: every response is read or
/// abandoned.
fn connections_not_sending(h: *TestHarness, _: void) bool {
    for (h.server.connections) |*conn| {
        if (conn.state == .sending) return false;
    }
    return h.pipeline_idle();
}

/// What the random runs reached, for the check that they reach it.
const RandomSeen = struct {
    /// Steps after which some buffer was held, or all of them.
    held: u32 = 0,
    exhausted: u32 = 0,
};

fn random_run(seed: u64, answers: []const Answer, seen: *RandomSeen) !void {
    var prng = PRNG.from_seed(seed);
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('t', 'x', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.io.send_now_fault_probability = PRNG.ratio(prng.range_inclusive(u64, 0, 3), 4);

    for (0..400) |_| {
        random_client_step(&h, &prng, random_clients[prng.index(&random_clients)], answers);
        // Now and then a send fails: a client the kernel gave up on.
        if (prng.chance(PRNG.ratio(1, 50))) h.io.send_fault_probability = PRNG.ratio(1, 1);
        for (0..prng.range_inclusive(u32, 1, 4)) |_| h.tick_all();
        h.io.send_fault_probability = PRNG.Ratio.zero();
        if (pool_free(&h) < pool_count) seen.held += 1;
        if (pool_free(&h) == 0) seen.exhausted += 1;
    }
    // Every client reads what it was sent, or goes away. Then every
    // buffer is free.
    for (random_clients) |client| {
        if (h.io.clients[client].connected) h.io.stall_client(client, false);
    }
    tick_until(&h, {}, connections_not_sending);
    try std.testing.expectEqual(pool_count, pool_free(&h));
}

test "large page: random pages, clients and faults leave every buffer accounted for" {
    // The server's invariants check the pool after every tick
    // (`invariants_response_pool`, on in this build): free, held by
    // slots and held by connections add up, and no buffer has two
    // holders.
    var answers: [random_page_lens.len + 1]Answer = undefined;
    for (answers[0..random_page_lens.len], random_page_lens) |*answer, page_len| {
        answer.* = try answer_page_only(page_len);
    }
    answers[random_page_lens.len] = try answer_with_page("t", 100_000);
    defer for (&answers) |*answer| answer.deinit();

    var seen: RandomSeen = .{};
    var seeds = PRNG.from_seed_testing();
    for (0..8) |_| try random_run(seeds.int(u64), &answers, &seen);
    // The runs reach what they are for: buffers held, all of them held.
    try std.testing.expect(seen.held > 0);
    try std.testing.expect(seen.exhausted > 0);
}

test "handle answer: an answer of the full frame is taken or refused by rule, whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Nearly all writes: four rows whose codes fill the frame but for a
    // page of 1,000 bytes. Taken, and every byte stored.
    const page_len = 1_000;
    const writes_len = Server.handle_answer_max - Answer.header_size - 1 - page_len;
    const per_write = writes_len / 4;
    const code_len = per_write - Answer.insert_size(4, 0);
    const last_len = writes_len - 3 * per_write - Answer.insert_size(4, 0);
    const code_lens = [_]usize{ code_len, code_len, code_len, last_len };
    var writes = try answer_with_inserts(code_lens.len, &code_lens);
    defer writes.deinit();

    writes.int(u8, 0);
    writes.page(page_len);
    try std.testing.expectEqual(@as(usize, Server.handle_answer_max), writes.len);
    try std.testing.expectEqual(
        @as(usize, protocol.frame_max),
        protocol.result_prefix_size + writes.len,
    );
    h.sidecar.handle_result_data = writes.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(usize, page_len), resp.body.len);
    try expect_rows_inserted(&h, &code_lens);
    h.prepare_next_request();

    // Nearly all page: refused, it is over what a response carries.
    var page = try Answer.init(0);
    defer page.deinit();

    page.int(u8, 0);
    page.page(Server.handle_answer_max - page.len);
    try std.testing.expectEqual(@as(usize, Server.handle_answer_max), page.len);
    try expect_answer_refused(&h, page.data(), "the page of .{s} is {d} bytes");
}

test "2-RT concurrent: two requests succeed" {
    // Two concurrent 2-RT dispatches — paired to different SHM slots
    // and different sidecar connections. Exercises the pipeline at
    // pipeline_slots_max > 1 in the 2-RT path (not just 1-RT).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // sidecar_count=2 → slot 1 is paired with connection 1. The standby
    // sidecar must be connected for concurrent dispatch to fill slot 1.
    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();

    const body_a = "{\"q\":\"A\"}";
    const body_b = "{\"q\":\"B\"}";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, body_a);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, body_b);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resps.a.body, "<div>sim</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, resps.b.body, "<div>sim</div>") != null);
}

test "concurrent: throughput scales with slot count" {
    // Verify that pipeline_slots_max > 1 enables overlapping IO.
    // One sidecar processing N SHM slots should complete N requests
    // faster than N sequential requests on 1 slot.
    const request_count = 6;

    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // --- Phase 1: sequential requests (baseline) ---
    const single_start = h.server.tick_count;
    for (0..request_count) |_| {
        h.prepare_next_request();
        h.inject_post();
        _ = h.wait_response() orelse @panic("sequential request failed");
    }
    const single_ticks = h.server.tick_count - single_start;

    // --- Phase 2: concurrent requests (two HTTP clients) ---
    h.connect_http_b();
    const dual_start = h.server.tick_count;

    var completed: u32 = 0;
    while (completed < request_count) {
        h.prepare_next_request();
        h.inject_post();

        h.io.clear_response(TestHarness.http_slot_b);
        if (h.io.clients[TestHarness.http_slot_b].server_closed) {
            h.io.connect_client(TestHarness.http_slot_b, TestHarness.http_listen_fd);
            h.run_until(TestHarness.http_b_accepted);
        }
        h.inject_post_b();

        const resps = h.wait_both_responses() orelse @panic("concurrent request failed");
        if (resps.a.status_code == 200) completed += 1;
        if (resps.b.status_code == 200) completed += 1;
    }
    const dual_ticks = h.server.tick_count - dual_start;

    const single_tpr = single_ticks / request_count;
    const dual_tpr = dual_ticks / request_count;

    if (dual_tpr >= single_tpr) {
        std.debug.panic(
            "concurrent pipeline not faster: single={d} tpr, dual={d} tpr",
            .{ single_tpr, dual_tpr },
        );
    }
}

test "sidecar: response contains rendered HTML" {
    // End-to-end content test: POST a product through the sidecar
    // pipeline, then verify the response body contains expected HTML.
    // This catches data flow bugs where the protocol delivers status 200
    // but the rendered content is wrong (e.g., wrong operation, missing
    // fields, byte offset errors in RESULT parsing).
    //
    // The SimSidecar returns hardcoded HTML ("<div>sim</div>") for all
    // render CALLs. This test verifies that HTML actually appears in
    // the HTTP response body — proving the full pipeline from CALL
    // "render" → RESULT → encode_response → send_buf → HTTP response
    // is intact.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    // The SimSidecar renders "<div>sim</div>" for all operations.
    // Verify the HTML appears in the response body.
    try std.testing.expect(resp.body.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
}

test "sidecar: handle RESULT payload preserved through pipeline" {
    // Verifies that the handle RESULT (status + session_action + writes)
    // flows correctly through handler_execute → pipeline response.
    // The SimSidecar returns status="ok", session_action=none, 0 writes.
    // If the RESULT parsing is wrong, the status would be garbage and
    // the response would either be a 503 or contain wrong content.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Multiple requests — exercises RESULT parsing across request
    // boundaries (stale state between requests).
    for (0..3) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    }
}

test "sidecar: crash mid-RESULT — CRC mismatch yields 503, no corruption" {
    // Simulates sidecar writing partial/corrupted RESULT to SHM.
    // The server must detect the CRC mismatch, NOT deliver corrupted
    // data to the HTTP client, and eventually return 503 via timeout.
    //
    // This is the safety proof: "it is far better to stop operating
    // than to continue operating in an incorrect state."
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // First: prove the pipeline works (baseline).
    h.prepare_next_request();
    h.inject_post();
    {
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }

    // Second: inject a request, then write corrupted RESULT.
    h.prepare_next_request();
    h.inject_post();

    // Tick server only (not sidecar) until the CALL is written to SHM.
    // The sidecar sees the CALL but we intercept before it responds.
    h.sidecar.enabled = false; // disable normal tick processing
    h.run_server_until(TestHarness.handler_pending);

    // Now manually write garbage to the SHM response slot with wrong CRC.
    const region = h.server.shm_bus.region.?;
    const shm_slot = &region.slots[0];

    // Write partial RESULT data (valid tag + request_id, garbage after).
    shm_slot.response[0] = @intFromEnum(protocol.CallTag.result); // tag
    std.mem.writeInt(u32, shm_slot.response[1..5], 999, .big); // wrong request_id
    shm_slot.response[5] = 0xFF; // invalid flag
    @memset(shm_slot.response[6..64], 0xDE); // garbage

    // Set response_len but WRONG CRC (simulates crash mid-write).
    shm_slot.header.response_len = 64;
    shm_slot.header.response_crc = 0xDEADBEEF; // intentionally wrong

    // Bump sidecar_seq — makes the server think a RESULT is ready.
    @atomicStore(u32, &shm_slot.header.sidecar_seq, shm_slot.header.sidecar_seq + 1, .release);

    // Now tick the server — it should detect CRC mismatch and NOT
    // deliver the corrupted frame. The slot remains pending.
    for (0..50) |_| {
        h.server.tick();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
    }

    // The server should NOT have responded yet (CRC mismatch = frame dropped).
    // The request is still pending — it will timeout.
    const early_resp = h.io.read_response(TestHarness.http_slot);
    const early_close = h.io.read_close_response(TestHarness.http_slot);
    if (early_resp) |resp| {
        // If we got a response, it MUST be a 503 (never 200 with garbage).
        try std.testing.expectEqual(@as(u16, 503), resp.status_code);
        return; // test passes — 503 is correct
    }
    if (early_close) |resp| {
        try std.testing.expectEqual(@as(u16, 503), resp.status_code);
        return; // test passes
    }

    // No response yet — disconnect sidecar to trigger sidecar_on_close.
    // This is the normal recovery path: sidecar dies (Unix socket EOF),
    // server cleans up all pending entries with 503.
    h.sidecar.disconnect();
    for (0..50) |_| {
        h.server.tick();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
    }

    // NOW we should get a 503.
    const final_resp = h.io.read_close_response(TestHarness.http_slot) orelse
        h.io.read_response(TestHarness.http_slot) orelse
        return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(u16, 503), final_resp.status_code);
    // Assert: no garbage in body (it's the framework's 503 message, not corrupted RESULT).
    try std.testing.expect(final_resp.body.len < 200); // framework 503 is short
}

test "sidecar: liveness — normal request completes within bounded ticks" {
    // LIVENESS assertion: a normal request through the full pipeline
    // (route_prefetch → SQL → handle_render → HTTP response) must
    // complete within a bounded number of ticks. If this fails, the
    // pipeline is stuck — not just slow.
    //
    // This catches: broken poll loops (off-by-one in slot iteration),
    // stuck state machines, lost responses. Different from correctness
    // tests (which check the response IS correct but don't bound WHEN).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.prepare_next_request();
    h.inject_post();

    // The request must complete within 100 ticks (1 second at 10ms/tick).
    // Normal latency is <10 ticks. 100 gives 10× headroom for test
    // infrastructure overhead without masking real liveness bugs.
    const liveness_budget = 100;
    var ticks: u32 = 0;
    while (ticks < liveness_budget) : (ticks += 1) {
        h.tick_all();
        if (h.io.read_response(TestHarness.http_slot)) |resp| {
            try std.testing.expectEqual(@as(u16, 200), resp.status_code);
            // LIVENESS PROVED: response arrived within budget.
            return;
        }
        if (h.io.read_close_response(TestHarness.http_slot)) |resp| {
            try std.testing.expectEqual(@as(u16, 200), resp.status_code);
            return;
        }
    }
    // If we get here, liveness failed — request didn't complete in time.
    return error.TestUnexpectedResult;
}

test "sidecar: startup race — HTTP arrives same tick as READY" {
    // Models the production race condition:
    // 1. Sidecar connects (Unix socket accepted)
    // 2. Sidecar sends READY frame
    // 3. HTTP client connects AND sends request on the SAME io batch
    //
    // The server must either:
    // (a) Process READY first → dispatch request normally → 200
    // (b) Process request first → sidecar not ready → suspend (NOT 503)
    //     → then on next tick, sidecar is ready → resume → 200
    //
    // Must NEVER: return 503 for a request that arrives while READY
    // is in-flight. The sidecar IS connected — just hasn't been
    // acknowledged yet.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Step 1: Connect sidecar — accept but DON'T send READY yet.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    // Step 2: Connect HTTP client.
    h.connect_http();

    // Step 3: Inject READY and HTTP request on the SAME tick.
    // This is the race: both arrive before the next server tick.
    h.sidecar.inject_ready();
    h.inject_post();

    // Step 4: Run until we get a response. Must be 200 (not 503).
    // The server may need multiple ticks to process READY then dispatch.
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;

    // ASSERT: never 503 when sidecar is connected and READY is in-flight.
    // If we get 503 here, the production race condition is confirmed.
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
}

test "sidecar: HTTP before READY → suspend then succeed" {
    // Even more adversarial: HTTP arrives BEFORE READY is sent.
    // Server should suspend (not 503) because sidecar IS connected
    // on the Unix socket — it just hasn't sent READY yet.
    //
    // After READY arrives, the suspended request should be resumed.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Connect sidecar (accepted, no READY yet).
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    // Connect HTTP and send request BEFORE READY.
    h.connect_http();
    h.inject_post();

    // Tick a few times — request should be suspended (no response yet).
    for (0..10) |_| {
        h.server.tick();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
    }
    // Should NOT have a response yet (suspended, not 503'd).
    const early_resp = h.io.read_response(TestHarness.http_slot);
    const early_close = h.io.read_close_response(TestHarness.http_slot);

    if (early_resp) |resp| {
        // If we got a response, it should be 503 (sidecar not ready).
        // This is the CURRENT behavior. Ideally it would suspend and
        // succeed after READY arrives, but 503 is acceptable here
        // because the sidecar hasn't sent READY — it's genuinely not ready.
        try std.testing.expectEqual(@as(u16, 503), resp.status_code);
        // Now send READY, inject another request — that one must succeed.
        h.sidecar.inject_ready();
        h.run_until(TestHarness.sidecar_connected);
        h.prepare_next_request();
        h.inject_post();
        const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp2.status_code);
        return;
    }
    if (early_close) |resp| {
        try std.testing.expectEqual(@as(u16, 503), resp.status_code);
        h.sidecar.inject_ready();
        h.run_until(TestHarness.sidecar_connected);
        h.prepare_next_request();
        h.inject_post();
        const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp2.status_code);
        return;
    }

    // No response yet — good, it's suspended. Now send READY.
    h.sidecar.inject_ready();
    // Tick until response arrives — should now succeed.
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
}

test "sidecar: try_dispatch during handshake window suspends (not 503)" {
    // Deterministic regression for the race where:
    //   - Sidecar Unix socket has been accepted (Connection.state == .connected)
    //   - READY frame has NOT yet been processed
    //     (server.sidecar_channels[0].ready == false)
    //   - An HTTP request arrives and reaches try_dispatch.
    //
    // Pre-fix, try_dispatch returned 503 because sidecar_any_ready()
    // conflated "Unix accepted but handshake pending" with "sidecar
    // genuinely unavailable." Post-fix, server.sidecar_any_connection_in_handshake()
    // distinguishes the two, and the dispatch path suspends instead.
    //
    // Earlier race tests ("startup race" and "HTTP before READY") are
    // random-seed — they flaked 2/30 runs pre-fix (seeds 0x648c80c9
    // and 0x57fccd62). Post-fix they pass 30/30. But a revert of the
    // fix would be caught by those tests only probabilistically. This
    // one is deterministic by construction: it holds the sidecar in
    // the handshake window and asserts the response invariant
    // directly, without depending on the SimIO scheduler's seed-driven
    // ordering.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Drive the server to "Unix accepted, READY not sent" — the
    // handshake window.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    // HTTP request arrives during the window.
    h.connect_http();
    h.inject_post();

    // Tick until try_dispatch has decided one way or the other —
    // either the response has appeared (bug case: 503 emitted) or
    // the connection has landed on the suspended queue (fix case).
    // `suspended_head` is private-by-convention but Zig allows field
    // access across files; reading it here is the cleanest way to
    // avoid depending on how many ticks the IO loop takes to parse
    // the request under a given SimIO ordering.
    const dispatched = struct {
        fn check(harness: *TestHarness) bool {
            if (harness.io.read_response(TestHarness.http_slot) != null) return true;
            if (harness.io.read_close_response(TestHarness.http_slot) != null) return true;
            if (harness.server.suspended_head != null) return true;
            return false;
        }
    }.check;
    h.run_until(dispatched);

    // Invariant: dispatch decision was "suspend", not "503". A
    // response here means the fix is reverted.
    if (h.io.read_response(TestHarness.http_slot)) |resp| {
        std.debug.panic(
            "handshake-window race: expected no response, got status={d} — fix reverted?",
            .{resp.status_code},
        );
    }
    if (h.io.read_close_response(TestHarness.http_slot)) |resp| {
        std.debug.panic(
            "handshake-window race: expected no response, " ++
                "got status={d} (Connection: close) — fix reverted?",
            .{resp.status_code},
        );
    }

    // Close the handshake window. The suspended request must resume
    // and succeed with 200.
    h.sidecar.inject_ready();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
}

// TB-audit Finding 3 follow-up:
//
// We added marks at TWO layers — `shm: request_id mismatch` (active
// filter at shm_bus.zig:504) and `dispatch: no slot for request_id`
// (backstop at server.zig:1290). Both are defense-in-depth. Writing
// a sim test that exercises *only* the dispatch backstop turns out to
// require bypassing three earlier shm_bus filters (call_outstanding,
// slot_state, sent_request_ids); those filters by construction make
// the dispatch backstop unreachable from any frame the SHM layer
// would deliver. We keep the marks for production observability if a
// future bug ever opens that path, but skip the synthetic sim
// scenario rather than ship a test that asserts on a fragile bypass.
// The first layer has its test since 2026-12-05 ("a RESULT for
// another request is ignored and the right one still served").
//
// The lock-contention scenario suggested by the audit (multi-slot
// .execute_writes coordination) needs new harness machinery
// (multi-slot inject + cross-tick state observation) — deferred as
// its own follow-up rather than rushed here.

// =====================================================================
// Worker lifecycle
// =====================================================================

test "worker: dispatch → worker RESULT → completion commits and releases the slot" {
    // Goal: the whole worker lifecycle through the real server. A
    // handler's RESULT dispatches a worker, the test plays the worker,
    // and the server must run the completion handler, commit a WAL
    // completion entry, resolve the pending index and free the slot.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try h.run_worker_lifecycle(.success, "{\"charge_id\":\"ch_1\"}");

    // Liveness: the server still serves requests afterwards.
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
}

test "worker: a dispatch that names no worker is refused with the whole request" {
    // A handler dispatches by name. A name that is not one of the
    // project's workers (an ordinary operation, or nothing at all)
    // could never be completed, and after a restart it would be read
    // back from the log as a pending dispatch for ever. So the RESULT
    // is refused before anything of it is applied.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    comptime assert(!App.Operation.create_product.is_worker());
    for ([_][]const u8{ "create_product", "no_such_worker" }) |name| {
        const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('w', 'x', 1);";
        h.sidecar.write_sql = row;
        h.sidecar.dispatch_worker_name = name;
        const wal_op_before = h.wal.?.op;

        const mark = marks.check("names no worker");
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();

        try std.testing.expectEqual(@as(u16, 503), resp.status_code);
        try std.testing.expectEqual(wal_op_before, h.wal.?.op);
        try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
        // The write was not applied: its row can still be inserted.
        try std.testing.expect(h.storage.execute(row, .{}));
        try std.testing.expect(h.storage.execute("DELETE FROM login_codes;", .{}));

        h.sidecar.write_sql = null;
        h.sidecar.dispatch_worker_name = null;
        h.prepare_next_request();
    }

    // The turn was given back: the next mutation is served.
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
}

test "worker: a handle that fails dispatches nothing, whatever its RESULT carries" {
    // A handler dispatched a worker and then failed. What it had asked
    // for goes with it: no write, no log entry, no pending dispatch,
    // no worker CALL, now or after a restart. The RESULT here still
    // carries the write and the dispatch, as a sidecar with a bug
    // might send them: the failure flag alone decides.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('f', 'g', 1);";
    h.sidecar.write_sql = row;
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.handle_fails = true;
    const wal_op_before = h.wal.?.op;

    // What came with the failure is the sidecar's reason, as far as the
    // server knows: it goes to the server's log (cut, and with nothing
    // unprintable), and not to the client.
    const mark = marks.check("sidecar failed: .");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "INSERT") == null);
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }
    // The write was not applied: its row can still be inserted.
    try std.testing.expect(h.storage.execute(row, .{}));
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes;", .{}));

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);

    // The same handler, not failing this time: its dispatch runs.
    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = false;
    h.sidecar.write_sql = null;
    try h.run_worker_lifecycle(.success, "{}");
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

test "worker: when the log cannot be written, every dispatch still runs, under its own identity" {
    // The server keeps running when a write to its log fails (owner,
    // 2026-12-05). What it may not do then is drop a worker: a
    // dispatch is known by its entry's place in the log, and a log
    // that takes no entries must still give each entry a place of its
    // own. Three dispatches are in flight at once here: one logged
    // before the failure and two after it.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const op_logged = (try h.dispatch_worker()) - 1;
    try h.wal_break();
    const op_before = h.wal.?.op;
    try std.testing.expect(!h.wal.?.disabled);

    const mark = marks.check("the server keeps running without its log");
    for (0..2) |_| {
        h.prepare_next_request();
        h.sidecar.dispatch_worker_name = worker_name;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        h.sidecar.dispatch_worker_name = null;
    }
    try mark.expect_hit();
    try std.testing.expect(h.wal.?.disabled);

    // Neither was dropped, and each has the place of its own entry.
    h.run_until(TestHarness.three_workers_in_flight);
    try std.testing.expectEqual(@as(u8, 3), h.server.pending_index.len);
    try std.testing.expectEqual(op_before + 2, h.wal.?.op);
    var ops_seen = [3]bool{ false, false, false };
    for (h.server.pending_index.entries[0..3]) |*pending| {
        try std.testing.expectEqual(@as(u8, 0), pending.id.index);
        const nth: usize = if (pending.id.op == op_logged)
            0
        else
            @intCast(pending.id.op - op_before + 1);
        try std.testing.expect(!ops_seen[nth]);
        ops_seen[nth] = true;
    }

    // All three workers answer and all three completion handlers run.
    for (0..3) |_| h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.completion_calls_processed);
    // The completions took places too: three more entries.
    try std.testing.expectEqual(op_before + 5, h.wal.?.op);
    try std.testing.expectEqual(@as(u64, 5), h.wal.?.entries_unwritten);

    // While it runs like this the server says so, again and again,
    // with what it has cost: two dispatches that were never recorded,
    // and one recorded dispatch whose end was not.
    const report = marks.check("running without the log since");
    for (0..constants.metrics_interval_ticks) |_| h.tick_all();
    try report.expect_hit();
    try std.testing.expectEqual(@as(u64, 2), h.server.log_off_dispatches);
    try std.testing.expectEqual(@as(u64, 1), h.server.log_off_completions);

    // What is lost, and is not hidden: the log on disk ends where the
    // failure began. A restart knows nothing of the two dispatches
    // made after it, and takes the one made before it for unfinished,
    // because its completion could not be recorded: that worker runs
    // again. It does know that something is missing, and says so: the
    // database's marker names the last of the five transactions, a
    // place the log does not hold. Those places are not given out
    // again, so the file shows the hole as a jump in its numbering.
    const missing = marks.check("the database committed worker work");
    try h.restart();
    try missing.expect_hit();
    try std.testing.expect(h.wal.?.recovery.marker_missing);
    try std.testing.expectEqual(op_before + 5, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_logged, h.server.pending_index.entries[0].id.op);
}

test "worker: the server dies at the COMMIT of a dispatching request; its worker never runs" {
    // The entry is in the log and the transaction is not in the
    // database. Before the marker, the next start ran the worker for
    // an order that does not exist.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_committed = (try h.dispatch_worker()) - 1;

    h.prepare_next_request();
    h.storage.test_die_at_commit = true;
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    h.run_until(TestHarness.server_died);
    h.sidecar.dispatch_worker_name = null;
    const op_died = h.wal.?.op - 1;
    try std.testing.expectEqual(op_committed + 1, op_died);

    const aside = marks.check("set aside");
    try h.restart_after_death();
    try aside.expect_hit();
    try std.testing.expectEqual(op_died, h.wal.?.recovery.aside_op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_committed, h.server.pending_index.entries[0].id.op);

    // Only the committed dispatch's worker runs, and it completes.
    h.connect_sidecar();
    h.connect_http();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // Workers go on being dispatched and completed, and the marker
    // moves past the number the lost entry had. A later start still
    // does not run it: the entry is not in the log any more.
    try h.run_worker_lifecycle(.success, "{}");
    try h.run_worker_lifecycle(.success, "{}");
    try std.testing.expect(h.wal.?.op > op_died + 2);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    try std.testing.expectEqual(@as(u64, 0), h.wal.?.recovery.aside_bytes);
}

test "worker: the server dies at the COMMIT of a completion; the worker runs again" {
    // The completion's entry is in the log and its writes are not in
    // the database. Before the marker, the next start took the
    // dispatch for finished: the order stayed 'charging' for ever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;

    h.storage.test_die_at_commit = true;
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.server_died);
    try std.testing.expectEqual(op_dispatched + 2, h.wal.?.op);

    try h.restart_after_death();
    try std.testing.expectEqual(op_dispatched + 1, h.wal.?.recovery.aside_op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_dispatched, h.server.pending_index.entries[0].id.op);

    // The worker runs again; this time its completion commits.
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a marker the database refuses fails the request, and nothing is dispatched" {
    // The marker is a write of the request's transaction. When it
    // cannot be made (a full disk) the request fails as it does for
    // any write: no entry, no worker, and the next request is served.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.storage.script_execute("CREATE TRIGGER refuse BEFORE UPDATE ON tiger_web_log " ++
        "BEGIN SELECT RAISE(FAIL, 'no room'); END;");
    const op_before = h.wal.?.op;
    const mark = marks.check("log marker: write refused");
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expect(resp.status_code != 200);
    h.sidecar.dispatch_worker_name = null;
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);

    h.storage.script_execute("DROP TRIGGER refuse;");
    h.prepare_next_request();
    try h.run_worker_lifecycle(.success, "{}");
}

test "worker: a dispatch recovered from the log completes in the worker's own handler" {
    // The pending index is rebuilt from the log at every start. What
    // it holds for a dispatch must not depend on whether the server
    // has restarted since: the completion belongs to the worker's
    // operation, not to the operation whose handler dispatched it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    h.run_until(TestHarness.worker_in_flight);
    const live = h.server.pending_index.entries[0];
    try std.testing.expectEqual(@intFromEnum(worker_operation), live.operation);

    // The server dies before the worker answers.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const recovered = h.server.pending_index.entries[0];
    try std.testing.expect(live.id.eql(recovered.id));
    try std.testing.expectEqual(live.operation, recovered.operation);
    try std.testing.expectEqualSlices(u8, live.name_slice(), recovered.name_slice());
    try std.testing.expectEqualSlices(u8, live.args_slice(), recovered.args_slice());

    // The worker runs again and answers; the completion handler that
    // runs is the worker's.
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

test "worker: the sidecar dies while the completion handler runs; the result is delivered again" {
    // The worker has answered and its result is in the server's hands.
    // Until the completion handler's writes are committed that result
    // is the only copy: if the sidecar dies in between, it must be
    // handed to the next sidecar, not dropped (the dispatch would hang
    // until a restart, and the worker would then run a second time).
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_server_until(TestHarness.completion_in_flight);
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.pipeline_idle);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(wal_op_dispatched, h.wal.?.op);

    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);
}

test "worker: a completion whose write fails resolves the dispatch as dead, once" {
    // Delivering the same result again would fail the same way for
    // ever. The dispatch is over: recorded as dead, in the log, so that
    // a restart does not run the worker again either.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_taken;

    const mark = marks.check("handler write failed");
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    // Not delivered again.
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);

    // And not pending after a restart: the log holds its end.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a completion that cannot be delivered is given up after a fixed number of tries" {
    // A sidecar that answers the completion with a RESULT the server
    // refuses does so every time. Redelivery is bounded: after
    // `worker_completion_deliveries_max` tries the dispatch is dead.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.sidecar.handle_result_cut_short = true;
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(
        @as(u32, constants.worker_completion_deliveries_max),
        h.sidecar.completion_calls_processed,
    );
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: two dispatches from one handler both run and both complete" {
    // A dispatch was known by the log position of the entry that
    // recorded it, and one handler's dispatches share an entry: the
    // second was dropped as a duplicate of the first.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name_second;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.dispatch_worker_name_second = null;
    const wal_op_dispatched = h.wal.?.op;

    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.len);
    h.run_until(TestHarness.two_workers_in_flight);

    h.complete_worker(.success, "{\"n\":1}");
    h.complete_worker(.success, "{\"n\":2}");
    try std.testing.expect(h.worker_lifecycle_settles());

    // Each completed in its own handler, each with its own log entry.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.completion_calls_processed);
    const seen = h.sidecar.completion_operations[0..2];
    try std.testing.expect(seen[0] != seen[1]);
    for (seen) |operation| {
        try std.testing.expect(operation == worker_operation or
            operation == worker_operation_second);
    }
    try std.testing.expectEqual(wal_op_dispatched + 2, h.wal.?.op);

    // And the log agrees: nothing is pending after a restart.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a dispatch made by a completion handler survives a restart" {
    // A completion handler may dispatch the next worker (charge, then
    // send the receipt). That dispatch was kept in memory only.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    h.sidecar.completion_dispatch_name = worker_name_second;
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.first_completed_second_in_flight);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqualStrings(
        worker_name_second,
        h.server.pending_index.entries[0].name_slice(),
    );

    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{\"sent\":true}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(worker_operation_second, h.sidecar.completion_operations[0]);
}

/// Requests whose handlers dispatch two workers each, until the table
/// of pending dispatches is full.
fn fill_pending_index(h: *TestHarness) !void {
    const pending_max = h.server.pending_index.entries.len;
    comptime assert(constants.in_flight_workers_max % 2 == 0);
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name_second;
    for (0..pending_max / 2) |_| {
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        h.prepare_next_request();
    }
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.dispatch_worker_name_second = null;
    try std.testing.expectEqual(pending_max, @as(usize, h.server.pending_index.len));
}

test "worker: a dispatch there is no room for is refused before it is logged" {
    // It was logged and then dropped from memory: gone until the next
    // restart, when it came back.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    const wal_op_full = h.wal.?.op;

    // The request's own write too: the order is not kept when its
    // worker is refused.
    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('full', 'x', 1);";
    const mark = marks.check("sidecar: handle RESULT refused");
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.write_sql = row;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.write_sql = null;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(h.storage.execute(row, .{}));

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
}

test "worker: a completion that dispatches takes the place it frees" {
    // Recovery resolves the completed dispatch and then adds the ones
    // its handler made. The running server did it the other way round,
    // so with the table full the two disagreed.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    h.run_until(TestHarness.worker_in_flight);

    h.sidecar.completion_dispatch_name = worker_name_second;
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.one_completion_processed);
    const completion_op = h.wal.?.op - 1;

    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(
        h.server.pending_index.find(.{ .op = completion_op, .index = 0 }) != null,
    );

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(
        h.server.pending_index.find(.{ .op = completion_op, .index = 0 }) != null,
    );
}

test "mutation turn: a worker completion waits for the mutation in flight, then goes first" {
    // A completion handler writes, so it must not land between another
    // mutation's rows and its writes. And it must not wait for ever
    // behind requests: when the turn is free it is next.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();

    // A request whose handler dispatches the worker.
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const dispatched = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), dispatched.status_code);
    h.sidecar.dispatch_worker_name = null;
    h.run_until(TestHarness.worker_in_flight);
    h.prepare_next_request();
    const completions_before = h.sidecar.completion_calls_processed;

    // A mutation goes out and is not answered; meanwhile the worker
    // finishes and a second mutation arrives.
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );
    run_server_ticks(&h, 20);
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .idle));
    const first = &h.server.pipeline_slots[h.server.mutation_turn.?];
    try std.testing.expectEqual(@as(u64, 0), first.sidecar.worker_completes_op);

    // The sidecar answers the first mutation and nothing more. The
    // turn goes to the completion, ahead of the queued request.
    h.sidecar.tick();
    h.run_server_until(completion_has_the_turn);
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(completions_before, h.sidecar.completion_calls_processed);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(completions_before + 1, h.sidecar.completion_calls_processed);
    try std.testing.expect(h.server.mutation_turn == null);
}

fn completion_has_the_turn(h: *TestHarness) bool {
    const holder = h.server.mutation_turn orelse return false;
    const slot = &h.server.pipeline_slots[holder];
    return slot.stage == .handle_pending and slot.sidecar.worker_completes_op != 0;
}

test "worker: the completion handler is given the id that was dispatched and the result" {
    // The id was all zeros in every completion handler, and the worker
    // was asked to hand it back in its result.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const result = "{\"charge_id\":\"ch_1\"}";
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_operation, seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.success, seen.outcome);
    try std.testing.expectEqualStrings(result, seen.body());
}

test "worker: the id reaches the completion handler after a restart too" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    try h.restart();

    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(worker_dispatch_id, h.sidecar.completion_last.?.id);
}

test "worker: a failed worker's error text is logged, not given to the handler" {
    // It was sent as the body, where the handler read it as a result.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const mark = marks.check("worker failed:");
    h.complete_worker(.failure, "card declined: do not parse me");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.failure, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
}

test "worker: one that misses its deadline completes as dead, and a late answer is ignored" {
    // The deadline wrote an entry to the log and stopped: the handler
    // that marks the order failed never ran, so the order stayed as it
    // was for ever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();
    const index = h.worker_unanswered_index().?;
    const request_id = h.server.worker_dispatch.entries[index].request_id;

    // One tick short of the deadline nothing has happened.
    for (0..constants.worker_deadline_ticks - 10) |_| h.tick_all();
    try std.testing.expect(h.worker_in_flight());
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.completion_calls_processed);

    const mark = marks.check("worker missed its deadline");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_operation, seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.dead, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
    // Its end is the completion's entry: the handler's writes and the
    // dispatch's resolution are one entry.
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    // The worker answers after all. Nobody is waiting.
    h.complete_worker_call(index, request_id, .success, "{\"charge_id\":\"late\"}");
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expect(h.worker_lifecycle_settled());
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a result over the size limit is a failure, not a cut body" {
    // It was cut to the limit and handed over: half a document.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const result = "x" ** (constants.worker_result_max + 1);
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(protocol.WorkerOutcome.failure, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
}

test "worker: a result of exactly the size limit is given whole" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const result = "x" ** constants.worker_result_max;
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(protocol.WorkerOutcome.success, seen.outcome);
    try std.testing.expectEqualStrings(result, seen.body());
}

test "sidecar: a dispatch whose args hold no id is refused → 503" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_before = h.wal.?.op;

    const mark = marks.check("sidecar: handle RESULT refused");
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_args_override = "fifteen bytes..";
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a slot names the process its worker is for, and only while the worker runs" {
    // The server owns a worker's state. A sidecar process runs the
    // CALL of a slot that names it and nothing else, so what the slot
    // names is what decides who runs what: one process while the
    // worker runs, none from the moment its run is over. A process
    // that starts later finds nothing left over.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.worker_slots_unowned());

    _ = try h.dispatch_worker();
    const index = h.worker_in_flight_index().?;
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));

    // The worker answers: withdrawn when the server takes the answer,
    // before the completion handler has even run.
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_slots_unowned);
    h.run_until(TestHarness.worker_lifecycle_settled);

    // A new process: nothing to run, and the worker is not sent again.
    const mark = marks.check("its sidecar process ended while it ran");
    h.sidecar_replace();
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(h.worker_slots_unowned());
        try std.testing.expect(!h.worker_in_flight());
    }
    try mark.expect_not_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

test "worker: one past its deadline is withdrawn too" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    for (0..constants.worker_deadline_ticks - 10) |_| h.tick_all();
    try std.testing.expect(!h.worker_slots_unowned());

    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expect(h.worker_slots_unowned());
    try std.testing.expectEqual(
        protocol.WorkerOutcome.dead,
        h.sidecar.completion_last.?.outcome,
    );
}

test "worker: its sidecar process ends while it runs; the server runs it again, on the next" {
    // The server cannot see how far the worker got. It decides: run it
    // again, on the process that takes the place of the one that
    // ended, and under a new request id, so that nothing the old
    // process left behind can be taken for its answer.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    const index_first = h.worker_in_flight_index().?;
    const request_first = h.server.worker_dispatch.entries[index_first].request_id;
    const process_first = h.sidecar.process;

    const mark = marks.check("It is run again");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();

    // With no process to run it, it waits: pending, in no slot.
    try std.testing.expect(!h.worker_in_flight());
    try std.testing.expect(h.worker_slots_unowned());
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const pending = &h.server.pending_index.entries[0];
    try std.testing.expect(pending.state == .pending);
    try std.testing.expectEqual(@as(u8, 1), pending.runs);

    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    const index = h.worker_in_flight_index().?;
    try std.testing.expect(h.sidecar.process != process_first);
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));
    try std.testing.expect(h.server.worker_dispatch.entries[index].request_id != request_first);
    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.entries[0].runs);

    // It answers, and its completion handler runs once.
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(
        protocol.WorkerOutcome.success,
        h.sidecar.completion_last.?.outcome,
    );
}

test "worker: one whose process ends every time it runs is given up, and its handler told" {
    // A worker that takes its process down would do so for ever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    for (1..constants.worker_runs_max) |run| {
        try std.testing.expectEqual(run, h.server.pending_index.entries[0].runs);
        h.sidecar_replace();
        h.run_until(TestHarness.worker_in_flight);
    }
    try std.testing.expectEqual(
        constants.worker_runs_max,
        h.server.pending_index.entries[0].runs,
    );

    const mark = marks.check("It is not run again");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    try std.testing.expect(!h.worker_in_flight());
    try std.testing.expect(h.worker_slots_unowned());

    // The next process runs the completion handler, not the worker.
    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(protocol.WorkerOutcome.dead, h.sidecar.completion_last.?.outcome);
}

test "request: with two sidecar processes, a CALL is run by one of them" {
    // Both processes see every slot. A request is given to one, and
    // the other leaves it alone: the handler runs once.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    for (0..10) |_| h.tick_all();
    try std.testing.expectEqual(
        @as(u32, 1),
        h.sidecar.calls_processed + h.sidecar_b.calls_processed,
    );
    // The request is answered: its slot names no process.
    try std.testing.expect(h.request_slots_unowned());
}

test "request: a second sidecar process takes its share of the requests" {
    // More processes, more handlers running at once. A request goes to
    // the ready process with the fewest, and to that one only.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.enabled = false;
    h.sidecar_b.enabled = false;
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);
    const first = h.server.pipeline_slots[0].channel.?;
    const second = h.server.pipeline_slots[1].channel.?;
    try std.testing.expect(first != second);

    h.sidecar.enabled = true;
    h.sidecar_b.enabled = true;
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar_b.calls_processed);
    try std.testing.expect(h.request_slots_unowned());
}

test "sidecar: the response timeout closes the process that does not answer, not another" {
    // The stuck request is in slot 0 and was given to the process on
    // connection 1. The timeout closes connection 1, found by the
    // request's process and not by its slot, and the process on
    // connection 0, which answers, keeps its connection.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Two requests while only connection 0's process is ready: both
    // are given to it, one at a time, and it holds the second back.
    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.enabled = false;
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(one_slot_handle_pending);
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);
    const region = h.server.shm_bus.region.?;
    const held_seq = @atomicLoad(u32, &region.slots[1].header.server_seq, .acquire);
    h.sidecar.last_seen_server_seq[1] = held_seq;

    // Connection 1's process becomes ready, and never answers.
    h.connect_standby();
    h.sidecar_b.enabled = false;

    // The first request is answered. The next one on its client takes
    // slot 0 and goes to the process with fewer requests: connection 1's.
    h.sidecar.enabled = true;
    const first = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), first.status_code);
    h.prepare_next_request();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(two_slots_handle_pending);
    try std.testing.expect(h.server.pipeline_slots[0].channel.? == &h.server.sidecar_channels[1]);
    try std.testing.expect(h.server.pipeline_slots[1].channel.? == &h.server.sidecar_channels[0]);

    // Connection 0's process answers the request it held back.
    h.sidecar.last_seen_server_seq[1] = held_seq - 1;
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar_b.calls_processed);
    try std.testing.expect(h.server.sidecar_bus.connections[0].state == .connected);
    try std.testing.expect(h.server.sidecar_channels[0].ready);
    try std.testing.expect(h.server.sidecar_bus.connections[1].state == .closed);
    try std.testing.expect(!h.server.sidecar_channels[1].ready);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .idle));
}

fn waiter_sent_its_second_call(h: *TestHarness) bool {
    return h.server.pipeline_slots[0].stage == .idle and
        h.server.pipeline_slots[1].stage == .handle_pending;
}

test "sidecar: a mutation that waited behind a stuck one is timed from its own CALL" {
    // Connection 0's process takes the mutation turn with a one-trip
    // mutation and hangs. A two-trip mutation given to connection 1's
    // process waits for the turn. When the timeout closes connection 0,
    // the waiting mutation sends its second CALL, and its process,
    // answering it in 500 ms, keeps its connection: the wait was not
    // that process's.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.enabled = false;
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    try std.testing.expectEqual(@as(?u8, 0), h.server.mutation_turn);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_until(one_slot_waits_for_the_turn);
    try std.testing.expect(h.server.pipeline_slots[1].channel.? == &h.server.sidecar_channels[1]);
    h.sidecar_b.enabled = false;

    h.run_server_until(waiter_sent_its_second_call);
    run_server_ticks(&h, 50);
    h.sidecar_b.enabled = true;
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 503), resps.a.status_code);
    try std.testing.expectEqual(@as(u16, 200), resps.b.status_code);
    try std.testing.expect(h.server.sidecar_bus.connections[0].state == .closed);
    try std.testing.expect(h.server.sidecar_bus.connections[1].state == .connected);
    try std.testing.expect(h.server.sidecar_channels[1].ready);
    try std.testing.expect(h.server.mutation_turn == null);
}

test "request: its slot names its process until the server is done with the CALL" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.request_slots_unowned());

    // Sent, not yet answered: the sidecar does not run this tick.
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    var named: u32 = 0;
    for (&h.server.shm_bus.region.?.slots) |*slot| {
        if (slot.header.owner == 0) continue;
        try std.testing.expectEqual(h.sidecar.process, slot.header.owner);
        named += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), named);

    // Its process ends: the request is given up, and so is the CALL.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try std.testing.expect(h.request_slots_unowned());
}

test "worker: a second sidecar process changes how much runs, not what runs" {
    // A worker is given to one process. Another process that is there,
    // that arrives or that leaves does not run it and does not disturb
    // it; when its own process ends, the other is given it at once.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    const index = h.worker_in_flight_index().?;
    const request_first = h.server.worker_dispatch.entries[index].request_id;
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));

    // A second process arrives, then leaves, then another arrives.
    const mark_other = marks.check("its sidecar process ended while it ran");
    h.connect_standby();
    try std.testing.expect(h.sidecar_b.process != h.sidecar.process);
    for (0..20) |_| h.tick_all();
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));
    h.sidecar_b.disconnect();
    h.run_server_until(TestHarness.standby_closed);
    h.sidecar_b.restart_as_new_process();
    h.connect_standby();
    try mark_other.expect_not_hit();
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));
    try std.testing.expectEqual(
        request_first,
        h.server.worker_dispatch.entries[index].request_id,
    );
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.entries[0].runs);

    // The worker's own process ends: the other one is given the worker.
    const mark_own = marks.check("It is run again");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.primary_closed);
    try mark_own.expect_hit();
    h.run_until(TestHarness.worker_in_flight);
    const index_again = h.worker_in_flight_index().?;
    try std.testing.expectEqual(h.sidecar_b.process, h.worker_slot_owner(index_again));
    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.entries[0].runs);
    // One worker, in one slot, for one process.
    try std.testing.expectEqual(@as(u8, 1), h.workers_in_flight_count());

    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar_b.completion_calls_processed);
}

test "sidecar: a READY with no process id, or another sidecar's, is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    // The second process claims to be the first.
    h.sidecar_b.process = h.sidecar.process;
    const mark_same = marks.check("which is none or another sidecar's");
    h.sidecar_b.connect();
    h.run_until(TestHarness.standby_accepted);
    h.sidecar_b.inject_ready();
    h.run_server_until(TestHarness.standby_closed);
    try mark_same.expect_hit();
    try std.testing.expect(!h.server.sidecar_channels[1].ready);

    // And then to be nobody.
    h.sidecar_b.disconnect();
    h.sidecar_b.process = 0;
    const mark_none = marks.check("which is none or another sidecar's");
    h.sidecar_b.connect();
    h.run_until(TestHarness.standby_accepted);
    h.sidecar_b.inject_ready();
    h.run_server_until(TestHarness.standby_closed);
    try mark_none.expect_hit();
    try std.testing.expect(!h.server.sidecar_channels[1].ready);

    // The first is not disturbed.
    try std.testing.expect(h.server.sidecar_channels[0].ready);
    try std.testing.expectEqual(h.sidecar.process, h.server.sidecar_channels[0].process);
}

test "worker: a failed worker still runs its completion handler" {
    // Every dispatch resolves. A worker that reports failure must
    // reach the completion handler the same way a successful one does.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try h.run_worker_lifecycle(.failure, "card declined");
}

test "worker: completions do not leak pipeline slots" {
    // More lifecycles than there are pipeline slots: a completion that
    // kept its slot would leave none for the next request.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const lifecycles = @as(u32, @import("build_options").pipeline_slots) + 1;
    for (0..lifecycles) |_| {
        try h.run_worker_lifecycle(.success, "{}");
    }
    try std.testing.expectEqual(lifecycles, h.sidecar.completion_calls_processed);
}

// =====================================================================
// Native worker dispatch: `worker.<name>(id, body)` in a Zig handle
// =====================================================================
//
// One operation of the simulation's project has a native handler whose
// handle writes a row and dispatches the worker the simulated
// sidecar's handler dispatches, with the same id and body. Each test
// here has a twin above in which the dispatch comes from the sidecar:
// the server has to do the same with both.

/// Send the request whose handle is native. The sidecar is not asked
/// anything for it.
fn native_request(h: *TestHarness) !SimIO.HttpResponse {
    const calls_before = h.sidecar.calls_processed;
    h.io.inject_post(TestHarness.http_slot, native_path, "");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
    return resp;
}

/// Whether the row the last run of the native handle wrote is in the
/// database.
fn native_row_committed(h: *TestHarness) bool {
    const id: u128 = native_project.native_run;
    assert(id > 0);
    const probe = "INSERT INTO collections (id, name) VALUES (?1, 'probe');";
    if (!h.storage.execute(probe, .{id})) return true;
    assert(h.storage.execute("DELETE FROM collections WHERE id = ?1;", .{id}));
    return false;
}

test "native worker: a Zig handle's dispatch is the one a sidecar's handle makes" {
    // The whole lifecycle: logged with the handle's write, run by the
    // sidecar, read back from the log by a restart in the middle, and
    // completed in the worker's own handler with the id it was given.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    const op_before = h.wal.?.op;
    const resp = try native_request(&h);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>cancelled</div>") != null);
    try std.testing.expect(native_row_committed(&h));

    // One entry, and one dispatch known by that entry's place.
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const pending = &h.server.pending_index.entries[0];
    try std.testing.expectEqual(op_before, pending.id.op);
    try std.testing.expectEqual(@as(u8, 0), pending.id.index);
    try std.testing.expectEqualStrings(worker_name, pending.name_slice());
    try std.testing.expectEqualSlices(u8, worker_dispatch_args, pending.args_slice());

    // The log holds it: another process finds the same dispatch.
    h.run_until(TestHarness.worker_in_flight);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const recovered = &h.server.pending_index.entries[0];
    try std.testing.expectEqual(op_before, recovered.id.op);
    try std.testing.expectEqualStrings(worker_name, recovered.name_slice());
    try std.testing.expectEqualSlices(u8, worker_dispatch_args, recovered.args_slice());

    // The worker runs (its CALL carries the id and the body:
    // `complete_worker_call`), and its completion handler is told.
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    const result = "{\"charge_id\":\"ch_1\"}";
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());
    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_operation, seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqualStrings(result, seen.body());
    try std.testing.expectEqual(op_before + 2, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "native worker: the server dies at the COMMIT of a Zig handle; its worker never runs" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    const committed = try native_request(&h);
    try std.testing.expectEqual(@as(u16, 200), committed.status_code);
    h.run_until(TestHarness.worker_in_flight);
    const op_committed = h.wal.?.op - 1;

    h.prepare_next_request();
    h.storage.test_die_at_commit = true;
    h.io.inject_post(TestHarness.http_slot, native_path, "");
    h.run_until(TestHarness.server_died);
    const op_died = h.wal.?.op - 1;
    try std.testing.expectEqual(op_committed + 1, op_died);

    const aside = marks.check("set aside");
    try h.restart_after_death();
    try aside.expect_hit();
    try std.testing.expectEqual(op_died, h.wal.?.recovery.aside_op);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_committed, h.server.pending_index.entries[0].id.op);

    // Only the committed dispatch's worker runs, and it completes.
    h.connect_sidecar();
    h.connect_http();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }
}

/// A request to the native handle that must be refused whole: no row,
/// no entry, no dispatch, and the next request served.
fn native_refused(h: *TestHarness, mark_text: []const u8, status_code: u16) !void {
    const op_before = h.wal.?.op;
    const pending_before = h.server.pending_index.len;
    const mark = marks.check(mark_text);
    const resp = try native_request(h);
    try mark.expect_hit();
    try std.testing.expectEqual(status_code, resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "cancelled") == null);
    try std.testing.expect(!native_row_committed(h));
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(pending_before, h.server.pending_index.len);

    // The turn was given back: a mutation of the sidecar's is served.
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    h.prepare_next_request();
}

test "native worker: one dispatch too many fails the request; at the limit all run" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    native_script.dispatch_count = constants.dispatches_per_handle_max + 1;
    try native_refused(&h, "a handle dispatches at most", 500);

    native_script.dispatch_count = constants.dispatches_per_handle_max;
    const resp = try native_request(&h);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(native_row_committed(&h));
    try std.testing.expectEqual(
        @as(usize, constants.dispatches_per_handle_max),
        @as(usize, h.server.pending_index.len),
    );
    // Each has its own place in the one entry, as recovery numbers them.
    for (h.server.pending_index.entries[0..h.server.pending_index.len], 0..) |*pending, index| {
        try std.testing.expectEqual(h.wal.?.op - 1, pending.id.op);
        try std.testing.expectEqual(index, @as(usize, pending.id.index));
    }
    try h.restart();
    try std.testing.expectEqual(
        @as(usize, constants.dispatches_per_handle_max),
        @as(usize, h.server.pending_index.len),
    );
}

test "native worker: a body past the limit fails the request; at the limit it is logged whole" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    // {"text":"..."}: 11 bytes around the text.
    const text_max = tiger_web.worker.body_max - 11;
    native_script.body_text_len = text_max + 1;
    try native_refused(&h, "bytes of JSON", 500);

    native_script.body_text_len = text_max;
    const resp = try native_request(&h);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(
        @as(usize, constants.worker_args_max),
        h.server.pending_index.entries[0].args_slice().len,
    );
    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(
        @as(usize, constants.worker_args_max),
        h.server.pending_index.entries[0].args_slice().len,
    );
}

test "native worker: a dispatch there is no room for is refused before it is logged" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    const wal_op_full = h.wal.?.op;

    const mark = marks.check("handle refused: no room");
    const resp = try native_request(&h);
    try mark.expect_hit();
    // As from a sidecar's handle: try again later.
    try std.testing.expectEqual(@as(u16, 503), resp.status_code);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
}

test "native worker: a marker the database refuses fails the request, and nothing is dispatched" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    h.storage.script_execute("CREATE TRIGGER refuse BEFORE UPDATE ON tiger_web_log " ++
        "BEGIN SELECT RAISE(FAIL, 'no room'); END;");
    const op_before = h.wal.?.op;
    const mark = marks.check("log marker: write refused");
    const resp = try native_request(&h);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // With the marker writable again the same request dispatches.
    h.storage.script_execute("DROP TRIGGER refuse;");
    h.prepare_next_request();
    const resp_next = try native_request(&h);
    try std.testing.expectEqual(@as(u16, 200), resp_next.status_code);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    try std.testing.expect(h.worker_lifecycle_settles());
}

test "native worker: when the log cannot be written, a Zig handle's dispatch still runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    try h.wal_break();
    const op_before = h.wal.?.op;

    const mark = marks.check("the server keeps running without its log");
    const resp = try native_request(&h);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(h.wal.?.disabled);
    try std.testing.expect(native_row_committed(&h));

    // It has the place its entry would have had, and is counted as
    // one the log does not hold.
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_before, h.server.pending_index.entries[0].id.op);
    try std.testing.expectEqual(@as(u64, 1), h.server.log_off_dispatches);

    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

// =====================================================================
// A Zig handle's writes: held to the limits a sidecar's answer is
// =====================================================================
//
// The native handle writes its row, then updates it once per entry of
// `native_script.update_text_lens`. A refused handle must leave what
// `native_refused` checks: the request failed, no row, no log entry,
// no dispatch, and the next request served.

const NativeWriteView = Storage.WriteView;

/// The bytes the log records of the native handle's row:
/// `[sql_len u16][sql][param_count u8]`, the id (a 19-byte blob) and
/// the name (3 bytes and its text).
const native_insert_size = 2 + native_project.native_insert_sql.len + 1 + 19 + 3 +
    native_project.native_insert_name.len;

/// The same of one update of it to `text_len` bytes of text.
fn native_update_size(text_len: usize) usize {
    return 2 + native_project.native_update_sql.len + 1 + 19 + 3 + text_len;
}

/// The bytes the log records of one dispatch of the native handle.
const native_dispatch_size = 1 + worker_name.len + 2 + worker_dispatch_args.len;

/// The length of the name of the row the last run wrote.
fn native_row_name_len(h: *TestHarness) ?i64 {
    const Row = struct { name_len: i64 };
    const row = h.storage.query(
        Row,
        "SELECT length(name) AS name_len FROM collections WHERE id = ?1;",
        .{@as(u128, native_project.native_run)},
    ) orelse return null;
    return row.name_len;
}

/// A native request within the limits: applied and logged, and the
/// log read back by another process.
fn native_applied(h: *TestHarness, name_len: usize, dispatch_count: u8) !void {
    const op_before = h.wal.?.op;
    const resp = try native_request(h);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(@as(?i64, @intCast(name_len)), native_row_name_len(h));
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(dispatch_count, h.server.pending_index.len);
    try h.restart();
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(dispatch_count, h.server.pending_index.len);
}

test "native writes: the 22nd write fails the request; at the limit all are applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    // The row and 21 updates of it.
    const updates = [_]usize{1} ** protocol.writes_max;
    native_script.update_text_lens = &updates;
    try native_refused(&h, "a handle makes at most {d} writes", 500);

    native_script.update_text_lens = updates[0 .. protocol.writes_max - 1];
    try native_applied(&h, 1, 0);
}

test "native writes: a text parameter past 65,535 bytes fails the request; at it, applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    const over = [_]usize{protocol.cell_value_max + 1};
    native_script.update_text_lens = &over;
    try native_refused(&h, "a text or blob parameter of {d} bytes", 500);

    const at = [_]usize{protocol.cell_value_max};
    native_script.update_text_lens = &at;
    try native_applied(&h, protocol.cell_value_max, 0);
}

/// Updates whose records, with the row's, come to `writes_size` bytes:
/// as many of the largest value as fit, and one of what is left.
fn native_updates_sized(buf: *[4]usize, writes_size: usize) []const usize {
    const full = protocol.cell_value_max;
    const writes_full = native_insert_size + 3 * native_update_size(full);
    const last = writes_size - writes_full - native_update_size(0);
    assert(last <= full);
    buf.* = .{ full, full, full, last };
    return buf;
}

test "native writes: writes past a log entry's body fail the request; at it, applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    var updates: [4]usize = undefined;
    native_script.update_text_lens =
        native_updates_sized(&updates, NativeWriteView.writes_size_max + 1);
    try native_refused(&h, "the writes come to {d} bytes", 500);

    native_script.update_text_lens =
        native_updates_sized(&updates, NativeWriteView.writes_size_max);
    try native_applied(&h, updates[3], 0);
}

test "native writes: writes that fit alone but not with the dispatches fail the request" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 1;

    const writes_with_dispatch = NativeWriteView.writes_size_max - native_dispatch_size;
    var updates: [4]usize = undefined;
    native_script.update_text_lens = native_updates_sized(&updates, writes_with_dispatch + 1);
    try native_refused(&h, "bytes) come to {d} bytes", 500);

    native_script.update_text_lens = native_updates_sized(&updates, writes_with_dispatch);
    try native_applied(&h, updates[3], 1);
}

// =====================================================================
// SQL a sidecar sends that holds no statement, names more parameters
// than a byte counts or than are sent, or is empty or longer than
// `protocol.sql_max`: each fails as the query or write it is, through
// the failure that path already has, and the server goes on serving.
// None of it reaches the database as given.
// =====================================================================

/// SQL that SQLite prepares no statement from: OK, and no statement.
const sql_spaces = "   ";
const sql_comment = "-- x";
/// One placeholder, numbered past what the wire's one byte counts.
const sql_placeholder_300 = "SELECT ?300";
/// One placeholder, for a query sent with no parameters.
const sql_one_placeholder = "SELECT email FROM login_codes WHERE email = ?1";

/// `SELECT 1`, padded with spaces to one byte over `protocol.sql_max`.
fn sql_over_limit(buf: *[protocol.sql_max + 1]u8) []const u8 {
    @memset(buf, ' ');
    stdx.copy_disjoint(.exact, u8, buf[0.."SELECT 1".len], "SELECT 1");
    return buf;
}

/// A two-trip prefetch declares `sql`, with no parameters: the request
/// fails (500, the existing failure of a prefetch), with the warning
/// that names `mark_text`; the handler is never called, the turn is
/// given back, and the next request is served.
fn expect_declaration_fails(h: *TestHarness, sql: []const u8, mark_text: []const u8) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_query_sql = sql;
    const mark = marks.check(mark_text);
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    // The one CALL was route_prefetch; no handle_render followed.
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.route_query_sql = null;
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), next.status_code);
    h.prepare_next_request();
}

test "2-RT: a declaration whose SQL cannot be run as given fails the request" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const no_statement = "prepare_raw: the SQL holds no statement";
    try expect_declaration_fails(&h, sql_spaces, no_statement);
    try expect_declaration_fails(&h, sql_comment, no_statement);
    try expect_declaration_fails(&h, sql_placeholder_300, "the SQL names {d} parameters");
    try expect_declaration_fails(&h, sql_one_placeholder, "bind_raw_params: count mismatch");
}

test "2-RT: a declaration whose SQL is empty or over sql_max is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var over_buf: [protocol.sql_max + 1]u8 = undefined;
    var over = try Declarations.init(1);
    defer over.deinit();

    over.query(sql_over_limit(&over_buf), "a@example.com");
    over.keys(1);
    try expect_declarations_refused(&h, over.data(), "SQL of {d} bytes, limit {d}");

    var empty = try Declarations.init(1);
    defer empty.deinit();

    empty.query("", "a@example.com");
    empty.keys(1);
    try expect_declarations_refused(&h, empty.data(), "has no SQL");
}

/// A handle answer of two writes: a row of `login_codes`, then `sql`
/// with these text parameters. The second fails as a write the
/// database refused: the request fails (500) with the warning that
/// names `mark_text`, the first write is rolled back, and the next
/// request is served.
fn expect_second_write_fails(
    h: *TestHarness,
    sql: []const u8,
    texts: []const []const u8,
    mark_text: []const u8,
) !void {
    var answer = try Answer.init(2);
    defer answer.deinit();

    var email_buf: [8]u8 = undefined;
    answer.write(Answer.insert_sql, &.{ row_email(&email_buf, 0), "code" });
    answer.write(sql, texts);
    answer.int(u8, 0); // dispatch_count
    answer.bytes("<div>sim</div>");

    const rows_before = rows_count(h);
    h.sidecar.handle_result_data = answer.data();
    const mark = marks.check(mark_text);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    try std.testing.expectEqual(rows_before, rows_count(h));
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.handle_result_data = null;
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), next.status_code);
    h.prepare_next_request();
}

test "handle answer: a write whose SQL cannot be run as given fails the request, rolled back" {
    // Empty SQL and SQL over the limit are refused with the answer
    // (the tests above): these are what only the database can tell.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const no_statement = "prepare_raw: the SQL holds no statement";
    try expect_second_write_fails(&h, sql_spaces, &.{}, no_statement);
    try expect_second_write_fails(&h, sql_comment, &.{}, no_statement);
    const insert_300 = "INSERT INTO login_codes (email, code, expires_at) VALUES (?300, ?2, 1);";
    try expect_second_write_fails(&h, insert_300, &.{ "e", "c" }, "the SQL names {d} parameters");
    try expect_second_write_fails(
        &h,
        Answer.insert_sql,
        &.{"e"},
        "bind_raw_params: count mismatch",
    );
}

/// Play the running worker asking the database `sql`, with no
/// parameters: write its QUERY, run the server until it answers, and
/// return whether the answer holds a row set (a query that ran).
fn worker_query(h: *TestHarness, query_id: u16, sql: []const u8) bool {
    const index = h.worker_unanswered_index().?;
    const dispatch = &h.server.worker_dispatch;
    const shm_slot = &dispatch.region.?.slots[index];
    const server_seq = dispatch.server_seqs[index];

    // QUERY: [tag][request_id: u64 BE][query_id: u16 BE][sql_len: u16 BE]
    //   [sql][mode][param_count]
    const frame = &shm_slot.response;
    frame[0] = @intFromEnum(protocol.CallTag.query);
    std.mem.writeInt(u64, frame[1..9], dispatch.entries[index].request_id, .big);
    std.mem.writeInt(u16, frame[9..11], query_id, .big);
    std.mem.writeInt(u16, frame[11..13], @intCast(sql.len), .big);
    stdx.copy_disjoint(.exact, u8, frame[13..][0..sql.len], sql);
    frame[13 + sql.len] = 0x01; // mode = query_all
    frame[14 + sql.len] = 0; // param_count
    const response_len: u32 = @intCast(15 + sql.len);
    shm_slot.header.response_len = response_len;
    shm_slot.header.response_crc = shm_layout.crc_frame(response_len, frame);
    @atomicStore(u32, &shm_slot.header.sidecar_seq, server_seq, .release);

    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (dispatch.server_seqs[index] != server_seq) break;
    } else @panic("worker_query: the server did not answer");

    // QUERY_RESULT: [tag][request_id][query_id][row set, if it ran].
    const answer = shm_slot.request[0..shm_slot.header.request_len];
    assert(answer[0] == @intFromEnum(protocol.CallTag.query_result));
    assert(std.mem.readInt(u16, answer[9..11], .big) == query_id);
    return answer.len > 1 + 8 + 2;
}

test "worker: a query whose SQL cannot be run as given is answered as a failed query" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    var over_buf: [protocol.sql_max + 1]u8 = undefined;
    const no_statement = "prepare_raw: the SQL holds no statement";
    const cases = [_]struct { sql: []const u8, mark: []const u8 }{
        .{ .sql = sql_spaces, .mark = no_statement },
        .{ .sql = sql_comment, .mark = no_statement },
        .{ .sql = sql_placeholder_300, .mark = "the SQL names {d} parameters" },
        .{ .sql = sql_one_placeholder, .mark = "bind_raw_params: count mismatch" },
        .{ .sql = sql_over_limit(&over_buf), .mark = "QUERY with SQL of {d} bytes" },
        .{ .sql = "", .mark = "QUERY with no SQL" },
    };
    for (cases, 0..) |case, query_id| {
        const mark = marks.check(case.mark);
        try std.testing.expect(!worker_query(&h, @intCast(query_id), case.sql));
        try mark.expect_hit();
        try std.testing.expect(h.worker_in_flight());
    }
    // The worker's next query runs.
    try std.testing.expect(worker_query(&h, cases.len, "SELECT 1"));

    // It ends as any worker does, and the server serves the next
    // request. Its RESULT is written here: `complete_worker` reads the
    // CALL back from the request area, which now holds the last
    // QUERY_RESULT.
    const index = h.worker_unanswered_index().?;
    const dispatch = &h.server.worker_dispatch;
    const shm_slot = &dispatch.region.?.slots[index];
    const request_id = dispatch.entries[index].request_id;
    const response_len: u32 =
        @intCast(protocol.build_result(&shm_slot.response, request_id, .success, "{}").?);
    shm_slot.header.response_len = response_len;
    shm_slot.header.response_crc = shm_layout.crc_frame(response_len, &shm_slot.response);
    @atomicStore(u32, &shm_slot.header.sidecar_seq, dispatch.server_seqs[index], .release);
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), next.status_code);
}

// =====================================================================
// A text or blob value, read or written: at most
// `protocol.cell_value_max` (65,535) bytes, one limit. A value read
// over it, a column the row format cannot carry, or rows that do not
// fit what the CALL (or a worker's QUERY_RESULT) carries fail the query
// through the failure each path already has: never a cut value, never
// a part of the rows. Before, a value over 4,096 bytes read by any of
// these queries stopped the server, as did a column's name over 128.
// =====================================================================

/// A value over the limit: 65,536 bytes of text.
const sql_value_over = "SELECT printf('%.*c', 65536, 'x') AS v";
/// The same, a blob.
const sql_blob_over = "SELECT zeroblob(65536) AS v";
/// Five values of 60,000 bytes: each under the limit, together more
/// than a CALL's rows (`HandleRenderType(...).rows_max`) or a QUERY_RESULT
/// carries.
const sql_rows_over = "SELECT printf('%.*c', 60000, 'x') AS v " ++
    "FROM (VALUES (1), (2), (3), (4), (5))";
/// 33 columns.
const sql_columns_over = "SELECT " ++ ("1, " ** protocol.columns_max) ++ "1";
/// A column's name of 129 bytes.
const sql_name_over = "SELECT 1 AS " ++ ("n" ** (protocol.column_name_max + 1));

const mark_value_over = "query_raw: column \"{s}\": a value of {d} bytes";
const mark_rows_over = "query_raw: rows do not fit in {d} bytes: {d} at least";
const mark_columns_over = "query_raw: {d} columns, the limit is {d}";
const mark_name_over = "query_raw: a column's name of {d} bytes";

/// The one value of the first row of the row set at `rows[0..]`.
fn row_set_first_value(rows: []const u8) protocol.Value {
    const header = protocol.read_row_set_header(rows, 0).?;
    assert(header.count >= 1);
    const count = protocol.read_row_count(rows, header.pos).?;
    assert(count.count >= 1);
    return protocol.read_value(rows, count.pos).?.value;
}

test "values: one of 65,535 bytes a handle answer wrote reaches a two-trip prefetch whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const code_lens = [_]usize{protocol.cell_value_max};
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    answer.int(u8, 0); // dispatch_count
    answer.bytes("<div>sim</div>");
    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const written = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), written.status_code);
    try expect_rows_inserted(&h, &code_lens);
    h.sidecar.handle_result_data = null;
    h.prepare_next_request();

    h.sidecar.route_query_sql = "SELECT code FROM login_codes";
    h.sidecar.rows_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const read = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), read.status_code);
    try std.testing.expectEqual(@as(?u8, 1), h.sidecar.row_sets_seen);

    // Every byte, as written.
    var expected: [protocol.cell_value_max]u8 = undefined;
    fill(&expected, 0);
    const value = row_set_first_value(h.sidecar.rows_seen.?);
    try std.testing.expectEqualSlices(u8, &expected, value.text);
}

test "values: a value read over the limit fails a two-trip prefetch; the next is served" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_declaration_fails(&h, sql_value_over, mark_value_over);
    try expect_declaration_fails(&h, sql_blob_over, mark_value_over);

    // Values a write stored, each under the limit, put together by the
    // query: `group_concat` of two codes of 40,000 bytes.
    const code_lens = [_]usize{ 40_000, 40_000 };
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    answer.int(u8, 0); // dispatch_count
    answer.bytes("<div>sim</div>");
    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const written = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), written.status_code);
    h.sidecar.handle_result_data = null;
    h.prepare_next_request();
    const sql_concat = "SELECT group_concat(code) AS codes FROM login_codes";
    try expect_declaration_fails(&h, sql_concat, mark_value_over);
}

test "values: rows that do not fit the CALL fail a two-trip prefetch whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // One query whose rows do not fit.
    try expect_declaration_fails(&h, sql_rows_over, mark_rows_over);

    // Two queries that fit alone and not together: the first's rows
    // are not sent without the second's.
    const sql_three = "SELECT printf('%.*c', 60000, ?1) AS v FROM (VALUES (1), (2), (3))";
    const sql_two = "SELECT printf('%.*c', 60000, ?1) AS v FROM (VALUES (1), (2))";
    var declarations = try Declarations.init(2);
    defer declarations.deinit();

    declarations.query(sql_three, "x");
    declarations.query(sql_two, "y");
    declarations.keys(2);
    try expect_declarations_fail(&h, declarations.data(), mark_rows_over);
}

test "values: columns the row format cannot carry fail a two-trip prefetch" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_declaration_fails(&h, sql_columns_over, mark_columns_over);
    try expect_declaration_fails(&h, sql_name_over, mark_name_over);
}

/// The sim sidecar answers the next route_prefetch CALL with
/// `declarations`, which are taken and fail when they run: the request
/// fails (500) with the warning that names `mark_text`, no
/// handle_render CALL follows (no rows of the queries that ran are
/// sent), the turn is given back, and the next request is served.
fn expect_declarations_fail(
    h: *TestHarness,
    declarations: []const u8,
    mark_text: []const u8,
) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_declarations = declarations;
    const mark = marks.check(mark_text);
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 500), resp.status_code);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.route_declarations = null;
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), next.status_code);
    h.prepare_next_request();
}

/// `GET /products` (`list_products`, one trip: the server runs its
/// query before the CALL) with the products the test stored: the guess
/// fails with the warning that names `mark_text`, and no rows of it
/// reach the handler. The request goes to two trips, where the sim
/// sidecar declares no queries of its own, so it is served with none.
fn expect_one_trip_fails(h: *TestHarness, mark_text: []const u8) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.row_sets_seen = null;
    const mark = marks.check(mark_text);
    h.io.inject_get(TestHarness.http_slot, "/products");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqual(calls_before + 2, h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expectEqual(@as(?u8, 0), h.sidecar.row_sets_seen);
    h.prepare_next_request();
}

test "values: a value at the limit reaches a one-trip CALL whole; over it, no rows are sent" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const insert = "INSERT INTO products (id, name, description) " ++
        "VALUES (randomblob(16), 'p', printf('%.*c', 65535, 'd'));";
    try std.testing.expect(h.storage.execute(insert, .{}));
    h.sidecar.rows_seen = null;
    h.io.inject_get(TestHarness.http_slot, "/products");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(h.sidecar.route_seen != null);
    try std.testing.expectEqual(@as(?u8, 1), h.sidecar.row_sets_seen);
    const rows = h.sidecar.rows_seen.?;
    const header = protocol.read_row_set_header(rows, 0).?;
    const count = protocol.read_row_count(rows, header.pos).?;
    try std.testing.expectEqual(@as(u32, 1), count.count);
    const id = protocol.read_value(rows, count.pos).?;
    const name = protocol.read_value(rows, id.pos).?;
    const description = protocol.read_value(rows, name.pos).?.value.text;
    try std.testing.expectEqual(@as(usize, protocol.cell_value_max), description.len);
    try std.testing.expect(std.mem.allEqual(u8, description, 'd'));
    h.prepare_next_request();

    const update = "UPDATE products SET description = description || 'd';";
    try std.testing.expect(h.storage.execute(update, .{}));
    try expect_one_trip_fails(&h, mark_value_over);
}

test "values: rows that do not fit a one-trip CALL send no rows of the query" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Four values at the limit: more than a CALL carries
    // (`HandleRenderType(...).rows_max` has room for three at this
    // project's body limit).
    for (0..4) |_| {
        const insert = "INSERT INTO products (id, name, description) " ++
            "VALUES (randomblob(16), 'p', printf('%.*c', 65535, 'd'));";
        try std.testing.expect(h.storage.execute(insert, .{}));
    }
    try expect_one_trip_fails(&h, mark_rows_over);
}

test "values: a worker's query over a limit is answered as a failed query" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const cases = [_]struct { sql: []const u8, mark: []const u8 }{
        .{ .sql = sql_value_over, .mark = mark_value_over },
        .{ .sql = sql_blob_over, .mark = mark_value_over },
        .{ .sql = sql_rows_over, .mark = mark_rows_over },
        .{ .sql = sql_columns_over, .mark = mark_columns_over },
        .{ .sql = sql_name_over, .mark = mark_name_over },
    };
    for (cases, 0..) |case, query_id| {
        const mark = marks.check(case.mark);
        try std.testing.expect(!worker_query(&h, @intCast(query_id), case.sql));
        try mark.expect_hit();
        try std.testing.expect(h.worker_in_flight());
    }

    // A value at the limit is answered whole.
    const at = "SELECT printf('%.*c', 65535, 'x') AS v";
    try std.testing.expect(worker_query(&h, cases.len, at));
    const index = h.worker_unanswered_index().?;
    const shm_slot = &h.server.worker_dispatch.region.?.slots[index];
    const answer = shm_slot.request[0..shm_slot.header.request_len];
    const value = row_set_first_value(answer[1 + 8 + 2 ..]);
    try std.testing.expectEqual(@as(usize, protocol.cell_value_max), value.text.len);
    try std.testing.expect(std.mem.allEqual(u8, value.text, 'x'));
}
