//! Zig sidecar benchmark — measures pure IPC overhead.
//!
//! Standalone binary that speaks the SHM CALL/RESULT protocol as a
//! separate process. No JS, no GC, no JIT, no event loop. Measures
//! the protocol + SHM overhead in isolation.
//!
//! Usage: zig-sidecar <shm-name> <socket-path>
//!
//! The difference between native in-process (70K) and this sidecar
//! tells us the exact IPC cost. The difference between this and the
//! TS sidecar (52K) tells us the exact Node.js runtime cost.

const std = @import("std");

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");
const stdx = @import("stdx");
const posix = std.posix;
const assert = std.debug.assert;
const Crc32 = std.hash.crc.Crc32;
const protocol = @import("framework/protocol.zig");
const shm_layout = @import("framework/shm_layout.zig");
const message = @import("project").message;

const REGION_HEADER_SIZE = 64;
const SLOT_HEADER_SIZE = 64;

const SlotState = enum(u8) {
    free = 0,
    call_written = 1,
    result_written = 2,
};

/// This process, as it tells the server in READY.
var process_id: u64 = 0;

pub fn main() !void {
    var args = std.process.args();
    _ = args.next(); // skip binary name
    const shm_name = args.next() orelse {
        std.io.getStdErr().writer().print(
            "Usage: zig-sidecar <shm-name> <socket-path>\n",
            .{},
        ) catch {};
        std.process.exit(1);
    };
    const socket_path = args.next() orelse {
        std.io.getStdErr().writer().print(
            "Usage: zig-sidecar <shm-name> <socket-path>\n",
            .{},
        ) catch {};
        std.process.exit(1);
    };

    const stdout = std.io.getStdOut().writer();

    // --- Map SHM region ---
    var shm_path_buf: [128]u8 = undefined;
    const shm_path_len = std.fmt.count("/{s}", .{shm_name});
    _ = std.fmt.bufPrintZ(&shm_path_buf, "/{s}", .{shm_name}) catch unreachable;
    const shm_path_z: [:0]const u8 = shm_path_buf[0..shm_path_len :0];

    const shm_fd = std.c.shm_open(shm_path_z, @as(c_int, 2), 0o600); // O_RDWR = 2
    if (shm_fd < 0) {
        try stdout.print("error: shm_open({s}) failed\n", .{shm_name});
        std.process.exit(1);
    }

    // Read header to get slot_count and frame_max.
    const header_map = posix.mmap(
        null,
        REGION_HEADER_SIZE,
        posix.PROT.READ | posix.PROT.WRITE,
        .{ .TYPE = .SHARED },
        shm_fd,
        0,
    ) catch {
        try stdout.print("error: mmap header failed\n", .{});
        std.process.exit(1);
    };
    const header_bytes: [*]const u8 = @ptrCast(header_map);
    const slot_count = std.mem.readInt(u16, header_bytes[0..2], .little);
    const frame_max = std.mem.readInt(u32, header_bytes[4..8], .little);
    // Boundary assertion: external data (mmap'd header) must be sane.
    assert(slot_count > 0 and slot_count <= 32);
    assert(frame_max > 0 and frame_max <= 32 * 1024 * 1024);
    const slot_pair_size = SLOT_HEADER_SIZE + frame_max * 2;
    const region_size = REGION_HEADER_SIZE + @as(usize, slot_count) * slot_pair_size;

    // Remap full region.
    _ = posix.munmap(header_map);
    const region_map = posix.mmap(
        null,
        region_size,
        posix.PROT.READ | posix.PROT.WRITE,
        .{ .TYPE = .SHARED },
        shm_fd,
        0,
    ) catch {
        try stdout.print("error: mmap region failed\n", .{});
        std.process.exit(1);
    };
    const region: [*]u8 = @ptrCast(region_map);

    try stdout.print(
        "[zig-sidecar] mapped {s}: {d} bytes, {d} slots\n",
        .{ shm_name, region_size, slot_count },
    );

    // --- Connect Unix socket + send READY ---
    const sock_fd = try connect_and_ready(socket_path);
    try stdout.print("[zig-sidecar] READY sent to {s}\n", .{socket_path});

    // --- Poll loop ---
    var last_seqs: [32]u32 = .{0} ** 32;
    var calls_processed: u64 = 0;

    try stdout.print("[zig-sidecar] polling...\n", .{});

    var polls: u32 = 0;
    while (true) {
        // A sidecar exits when its control socket closes: the server
        // is gone, and nothing else would stop this loop.
        polls +%= 1;
        if (polls % server_gone_check_interval == 0 and server_gone(sock_fd)) return;

        for (0..slot_count) |i| {
            const slot_offset = REGION_HEADER_SIZE + i * slot_pair_size;
            const hdr = region + slot_offset;

            const server_seq_ptr: *const u32 = @ptrCast(@alignCast(hdr));
            const server_seq = @atomicLoad(u32, server_seq_ptr, .acquire);
            if (!shm_layout.sequence_new(server_seq, last_seqs[i])) continue;
            last_seqs[i] = server_seq;

            // A CALL is run by the process its slot names.
            const owner_ptr: *const u64 = @ptrCast(@alignCast(hdr + shm_layout.slot_owner_offset));
            if (@atomicLoad(u64, owner_ptr, .acquire) != process_id) continue;

            // Read request.
            const request_len_ptr: *const u32 = @ptrCast(@alignCast(hdr + 8));
            const request_len = request_len_ptr.*;
            if (request_len > frame_max) continue;

            const request_area = hdr + SLOT_HEADER_SIZE;

            // Validate CRC.
            const stored_crc_ptr: *const u32 = @ptrCast(@alignCast(hdr + 16));
            const stored_crc = stored_crc_ptr.*;
            if (stored_crc == 0) continue; // sentinel
            var crc = Crc32.init();
            crc.update(std.mem.asBytes(&request_len));
            crc.update(request_area[0..request_len]);
            if (crc.final() != stored_crc) continue;

            const call = call_parse(request_area[0..request_len]) orelse continue;
            const request_id = call.request_id;
            const name = call.name;

            // Build RESULT.
            const response_area = hdr + SLOT_HEADER_SIZE + frame_max;
            var rpos: usize = 0;

            if (std.mem.eql(u8, name, "handle_render") or std.mem.eql(u8, name, "route_prefetch")) {
                // Build RESULT: [tag][request_id][flag][payload]
                const result_data = build_minimal_result(name, call.args);
                rpos = protocol.build_result(
                    response_area[0..frame_max],
                    request_id,
                    .success,
                    result_data.data[0..result_data.len],
                ) orelse continue;
            } else {
                rpos = protocol.build_result(
                    response_area[0..frame_max],
                    request_id,
                    .success,
                    "",
                ) orelse continue;
            }

            // Write response metadata.
            const resp_len: u32 = @intCast(rpos);
            const resp_len_ptr: *u32 = @ptrCast(@alignCast(hdr + 12));
            resp_len_ptr.* = resp_len;

            var resp_crc = Crc32.init();
            resp_crc.update(std.mem.asBytes(&resp_len));
            resp_crc.update(response_area[0..resp_len]);
            const resp_crc_ptr: *u32 = @ptrCast(@alignCast(hdr + 20));
            resp_crc_ptr.* = resp_crc.final();

            // slot_state = result_written
            hdr[24] = @intFromEnum(SlotState.result_written);

            // Bump sidecar_seq.
            const sidecar_seq_ptr: *u32 = @ptrCast(@alignCast(hdr + 4));
            @atomicStore(
                u32,
                sidecar_seq_ptr,
                shm_layout.sequence_next(@atomicLoad(u32, sidecar_seq_ptr, .monotonic)),
                .release,
            );

            calls_processed += 1;
        }
    }
}

/// How many passes over the slots between looks at the control
/// socket: one look is a system call, a pass is not.
const server_gone_check_interval = 4096;

/// Whether the server closed the control socket. It sends nothing on
/// it, so anything but "nothing to read yet" is the end. The socket
/// is non-blocking (`connect_and_ready`).
fn server_gone(sock_fd: posix.fd_t) bool {
    var byte: [1]u8 = undefined;
    const n = posix.recv(sock_fd, &byte, 0) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => return true,
    };
    return n == 0;
}

const Call = struct {
    request_id: u64,
    name: []const u8,
    args: []const u8,
};

/// A CALL as `protocol.build_call` writes it:
/// [tag][request_id: u64 BE][name_len: u16 BE][name][args]. Null for
/// anything else.
fn call_parse(payload: []const u8) ?Call {
    const header_size = 1 + 8 + 2;
    if (payload.len < header_size) return null;
    if (payload[0] != @intFromEnum(protocol.CallTag.call)) return null;
    const name_len = std.mem.readInt(u16, payload[9..11], .big);
    if (header_size + name_len > payload.len) return null;
    return .{
        .request_id = std.mem.readInt(u64, payload[1..9], .big),
        .name = payload[header_size..][0..name_len],
        .args = payload[header_size + name_len ..],
    };
}

test "call_parse reads what the server's build_call writes" {
    var buf: [128]u8 = undefined;
    const request_id: u64 = 0x0102_0304_0506_0708;
    const len = protocol.build_call(&buf, request_id, "handle_render", "args!").?;
    const call = call_parse(buf[0..len]).?;
    try std.testing.expectEqual(request_id, call.request_id);
    try std.testing.expectEqualStrings("handle_render", call.name);
    try std.testing.expectEqualStrings("args!", call.args);

    // Cut anywhere, it is not a CALL; nor is a frame of another kind.
    for (0..1 + 8 + 2 + "handle_render".len) |cut| {
        try std.testing.expect(call_parse(buf[0..cut]) == null);
    }
    buf[0] = @intFromEnum(protocol.CallTag.result);
    try std.testing.expect(call_parse(buf[0..len]) == null);
}

const MinimalResult = struct {
    data: [1024]u8,
    len: usize,
};

fn build_minimal_result(name: []const u8, _: []const u8) MinimalResult {
    var buf: [1024]u8 = undefined;
    var pos: usize = 0;

    if (std.mem.eql(u8, name, "handle_render")) {
        // [status_len: u16 BE]["ok"][session: u8][keep: u8][write_count: u8]
        // [dispatch_count: u8][item_count: u8][html item]
        std.mem.writeInt(u16, buf[pos..][0..2], 2, .big);
        pos += 2; // status_len
        buf[pos] = 'o';
        pos += 1;
        buf[pos] = 'k';
        pos += 1;
        buf[pos] = 0;
        pos += 1; // session: none
        buf[pos] = 0;
        pos += 1; // keep: none
        buf[pos] = 0;
        pos += 1; // write_count = 0
        buf[pos] = 0;
        pos += 1; // dispatch_count = 0
        pos += protocol.items_write_page(buf[pos..], "<div>zig-sidecar</div>");
    } else if (std.mem.eql(u8, name, "route_prefetch")) {
        // Minimal route result:
        // [operation: u16 BE][id: 16 bytes][body_len: u16 BE]
        // [query_count: u8][key_count: u8]
        std.mem.writeInt(u16, buf[pos..][0..2], 1, .big);
        pos += 2; // operation value (any non-zero)
        @memset(buf[pos..][0..16], 0);
        pos += 16; // id = zero
        std.mem.writeInt(u16, buf[pos..][0..2], 2, .big);
        pos += 2; // body_len
        buf[pos] = '{';
        pos += 1;
        buf[pos] = '}';
        pos += 1;
        buf[pos] = 0;
        pos += 1; // query_count = 0
        buf[pos] = 0;
        pos += 1; // key_count = 0
    }

    return .{ .data = buf, .len = pos };
}

fn connect_and_ready(path: []const u8) !posix.fd_t {
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);

    var addr: posix.sockaddr.un = .{ .path = undefined };
    stdx.copy_disjoint(.exact, u8, addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    try posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));

    // Build READY frame: [len: u32 BE][crc: u32 LE][READY payload].
    // This sidecar is compiled with the server, from the same Operation
    // enum and the same project file, so it reports the compiled-in
    // registry and the build's digest.
    const payload_size = protocol.ready_frame_size;
    var ready_payload: [payload_size]u8 = undefined;
    // The id of this process: a number no other sidecar process has
    // had. The server names it in the work it gives this process.
    while (process_id == 0) process_id = std.crypto.random.int(u64);
    const process = process_id;
    protocol.build_ready_frame(
        &ready_payload,
        comptime protocol.registry_checksum(message.Operation),
        process,
        // Unknown: this benchmark's handlers are compiled into it, and
        // its CALLs are never recorded for replay.
        0,
        @import("project").build_digest,
        // It runs requests: this benchmark's handlers dispatch no worker.
        .requests,
    );

    var wire_buf: [8 + payload_size]u8 = undefined;
    std.mem.writeInt(u32, wire_buf[0..4], payload_size, .big); // payload len
    var crc = Crc32.init();
    var len_le: [4]u8 = undefined;
    // CRC pre-image: LE matches shm_layout.crc_frame convention
    std.mem.writeInt(u32, &len_le, payload_size, .little);
    crc.update(&len_le);
    crc.update(&ready_payload);
    std.mem.writeInt(u32, wire_buf[4..8], crc.final(), .little);
    stdx.copy_disjoint(.exact, u8, wire_buf[8..], &ready_payload);

    _ = try posix.write(fd, &wire_buf);

    // From here the socket is only looked at (`server_gone`), never
    // waited on. Non-blocking on the descriptor, not per call: the
    // per-call flag (MSG_DONTWAIT) is Linux's, and Zig's darwin
    // `posix.MSG` is void, so it does not compile for macOS. Every
    // other flag of a fresh socket is clear.
    const flags_before = try posix.fcntl(fd, posix.F.GETFL, 0);
    assert(flags_before & @as(u32, @bitCast(posix.O{ .NONBLOCK = true })) == 0);
    _ = try posix.fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    return fd;
}
