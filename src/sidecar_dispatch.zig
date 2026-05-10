//! Sidecar dispatch — SHM CALL/RESULT wire helpers.
//!
//! After substep 2.3b-followup-bc this is just two free functions:
//! `build_handle_render_frame` (zero-copy direct write into the SHM
//! slot buffer for the 1-RT fast path) and `send_call` (CALL via the
//! bus's message-pool path, used for 2-RT route_prefetch).
//!
//! The state machine and pipeline live in framework/server.zig
//! (PipelineSlot.sidecar + commit_dispatch loop).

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
    request_id: u64,
    operation: message.Operation,
    id: u128,
    body: []const u8,
    rows_data: []const u8,
    row_set_count: u8,
) usize {
    const func_name = "handle_render";
    var pos: usize = 0;

    // CALL header: [tag:1][request_id:8 BE][name_len:2 BE][name]
    buffer[pos] = 0x10;
    pos += 1;
    std.mem.writeInt(u64, buffer[pos..][0..8], request_id, .big);
    pos += 8;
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

/// Send a CALL frame for an arbitrary function over the bus. Used for
/// 2-RT route_prefetch CALLs. The fast-path 1-RT combined CALL writes
/// directly into the SHM slot buffer via `build_handle_render_frame`
/// + `bus.finalize_slot_send` (see Server.send_combined_for_slot).
///
/// `slot_idx` pins the message to its SHM slot (1:1 mapping). The
/// `connection_index` parameter that older code passed has been
/// dropped: `SharedMemoryBus` ignores it (data plane is single-region,
/// slot-routed); multi-connection only exists at the Unix-socket
/// control plane (`sidecar_bus`), which doesn't use this function.
pub fn send_call(
    comptime Bus: type,
    bus: *Bus,
    slot_idx: u8,
    function_name: []const u8,
    args: []const u8,
    request_id: u64,
) bool {
    assert(function_name.len > 0);
    if (!bus.is_connection_ready(0)) {
        log.warn("send_call: bus not ready for {s}", .{function_name});
        return false;
    }
    if (!bus.can_send_to(0)) {
        log.warn("send_call: send queue full for {s}", .{function_name});
        return false;
    }

    const msg = bus.get_message();
    if (@hasField(Bus.Message, "slot_index")) {
        msg.slot_index = slot_idx;
    }
    const call_len = protocol.build_call(
        msg.buffer[Bus.frame_header_size..],
        request_id,
        function_name,
        args,
    ) orelse {
        bus.unref(msg);
        return false;
    };

    bus.send_message_to(0, msg, @intCast(call_len));
    return true;
}
