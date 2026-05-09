//! Sidecar dispatch — SHM CALL/RESULT wire helpers.
//!
//! Trimmed in substep 2.3b-4: state and pipeline now live in
//! framework/server.zig (PipelineSlot.sidecar + commit_dispatch loop).
//! This file is the wire-format module: frame builders and the
//! send_call helper that pushes a CALL onto the bus.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const log = std.log.scoped(.sidecar_dispatch);
const message = @import("message.zig");
const protocol = @import("protocol.zig");

/// Build a handle_render CALL frame directly into the SHM slot buffer.
/// Returns the total frame length.
pub fn build_handle_render_frame(
    buffer: []u8,
    request_id: u32,
    operation: message.Operation,
    id: u128,
    body: []const u8,
    rows_data: []const u8,
    row_set_count: u8,
) usize {
    const func_name = "handle_render";
    var pos: usize = 0;

    // CALL header: [tag:1][request_id:4 BE][name_len:2 BE][name]
    buffer[pos] = 0x10;
    pos += 1;
    std.mem.writeInt(u32, buffer[pos..][0..4], request_id, .big);
    pos += 4;
    std.mem.writeInt(u16, buffer[pos..][0..2], func_name.len, .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buffer[pos..][0..func_name.len], func_name);
    pos += func_name.len;

    // Args: [operation:1][id:16 LE][body_len:2 BE][body][row_set_count:1][rows...]
    buffer[pos] = @intFromEnum(operation);
    pos += 1;
    std.mem.writeInt(u128, buffer[pos..][0..16], id, .little);
    pos += 16;
    std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(body.len), .big);
    pos += 2;
    if (body.len > 0) {
        stdx.copy_disjoint(.exact, u8, buffer[pos..][0..body.len], body);
        pos += body.len;
    }
    buffer[pos] = row_set_count;
    pos += 1;
    if (rows_data.len > 0) {
        stdx.copy_disjoint(.exact, u8, buffer[pos..][0..rows_data.len], rows_data);
        pos += rows_data.len;
    }

    assert(pos <= buffer.len);
    return pos;
}

/// Comptime-parameterized wrapper holding the bus pointer + connection
/// index used by send_call. Vestigial after 2.3b-4 — exists only because
/// `Server` embeds it as a comptime-conditional field. A future cleanup
/// could move `bus` and `connection_index` directly onto Server and
/// inline send_call.
pub fn SidecarDispatchType(comptime Bus: type) type {
    return struct {
        const SidecarDispatch = @This();
        const max_slots = @import("framework/constants.zig").pipeline_slots_max;

        bus: ?*Bus = null,
        connection_index: u8 = 0,

        /// Send a CALL frame for an arbitrary function over the bus.
        /// Used for 2-RT route_prefetch CALLs. The fast-path 1-RT
        /// combined CALL writes directly into the SHM slot buffer
        /// via build_handle_render_frame + bus.finalize_slot_send
        /// (see Server.send_combined_for_slot).
        pub fn send_call(
            self: *SidecarDispatch,
            b: *Bus,
            function_name: []const u8,
            args: []const u8,
            request_id: u32,
            slot_idx: u8,
        ) bool {
            assert(function_name.len > 0);
            assert(slot_idx < max_slots);
            if (!b.is_connection_ready(self.connection_index)) {
                log.warn(
                    "send_call: connection {d} not ready for {s}",
                    .{ self.connection_index, function_name },
                );
                return false;
            }
            if (!b.can_send_to(self.connection_index)) {
                log.warn("send_call: send queue full for {s}", .{function_name});
                return false;
            }

            const msg = b.get_message();
            // Pin the message to the slot's SHM buffer (1:1 mapping).
            if (@hasField(Bus.Message, "slot_index")) {
                msg.slot_index = slot_idx;
            }
            const call_len = protocol.build_call(
                msg.buffer[Bus.frame_header_size..],
                request_id,
                function_name,
                args,
            ) orelse {
                b.unref(msg);
                return false;
            };

            b.send_message_to(self.connection_index, msg, @intCast(call_len));
            return true;
        }
    };
}
