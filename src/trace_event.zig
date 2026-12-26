const std = @import("std");
const assert = std.debug.assert;
const constants = @import("framework/constants.zig");
const project = @import("project");

/// Domain types — imported directly, same as TB's trace/event.zig
/// imports from tigerbeetle.zig, vsr.zig, and state_machine.zig.
/// The event definitions describe the system, which includes domain types.
pub const Operation = project.Operation;
pub const Status = project.Status;
/// Ours: how a request, worker completion or cron run the server gave
/// up on ended (the failure counters below).
pub const CancelOutcome = @import("framework/server.zig").CancelOutcome;

/// Maps an exhaustive enum value from an enum type that might potentially start with a non-zero
/// value or be sparse to a continuous index that fits within enum_count().
fn index_from_enum(enum_tag: anytype) u16 {
    const type_info = @typeInfo(@TypeOf(enum_tag));
    assert(type_info == .@"enum" or type_info == .@"union");

    const Enum = if (type_info == .@"enum")
        type_info.@"enum"
    else
        @typeInfo(type_info.@"union".tag_type.?).@"enum";
    assert(Enum.is_exhaustive);

    inline for (Enum.fields, 0..) |enum_field, i| {
        if (enum_field.value == @intFromEnum(enum_tag)) {
            return i;
        }
    } else unreachable;
}

/// Returns the count of an exhaustive enum.
fn enum_count(EnumOrUnion: type) u16 {
    const type_info = @typeInfo(EnumOrUnion);
    assert(type_info == .@"enum" or type_info == .@"union");

    const Enum = if (type_info == .@"enum")
        type_info.@"enum"
    else
        @typeInfo(type_info.@"union".tag_type.?).@"enum";
    assert(Enum.is_exhaustive);

    return Enum.fields.len;
}

/// Pipeline stage identifier — re-export of `framework/server.zig`'s
/// `CommitStage` so the dispatch state machine and the tracer share
/// one source. Mirrors TB at `trace/event.zig:9` which imports
/// `CommitStage` from `vsr/replica.zig`. Adding a stage to the server
/// automatically extends the tracer.
pub const Stage = @import("framework/server.zig").CommitStage;

/// Sidecar CALL function — the 4 protocol round-trips.
pub const CallFunction = enum {
    route,
    prefetch,
    handle,
    render,
};

// ---------------------------------------------------------------------------
// Base Event — further split into EventTracing and EventTiming.
//
// EventTracing tracks concurrent instances (one slot per in-flight span).
// EventTiming tracks aggregate statistics (one slot per timing signature).
//
// Same tag, different payloads, different array sizes.
// ---------------------------------------------------------------------------

pub const Event = union(enum) {
    // aggregate_only — fires every tick, too frequent for JSON spans
    tick,

    // Pipeline stage — one span per stage per slot
    pipeline_stage: struct {
        stage: Stage,
        slot: u8,
        // Null at .route (operation unknown); raw Operation enum value.
        op: ?u16 = null,
    },

    // Sidecar CALL→RESULT — one span per round-trip
    sidecar_call: struct {
        function: CallFunction,
        slot: u8,
        request_id: u32 = 0,
    },

    // Storage operation — one span per query or write
    storage_op: struct { slot: u8 },

    // Synchronization wait — not a boundary crossing
    handle_lock_wait: struct { slot: u8 },

    // WAL append — disk write after commit
    wal_append,

    // Metrics emission — self-traces the emit call
    metrics_emit,

    pub const Tag = std.meta.Tag(Event);

    /// Flatten the union for JSON — remove the extra indirection layer.
    pub fn jsonStringify(event: Event, jw: anytype) !void {
        switch (event) {
            inline else => |payload, tag| {
                if (@TypeOf(payload) == void) {
                    try jw.write("");
                } else if (tag == .pipeline_stage) {
                    try jw.write(.{
                        .stage = @tagName(payload.stage),
                        .slot = payload.slot,
                        .op = payload.op,
                    });
                } else if (tag == .sidecar_call) {
                    try jw.write(.{
                        .function = @tagName(payload.function),
                        .slot = payload.slot,
                        .request_id = payload.request_id,
                    });
                } else {
                    try jw.write(payload);
                }
            },
        }
    }

    /// Convert base Event to EventTracing or EventTiming.
    pub fn as(event: *const Event, EventType: type) EventType {
        return switch (event.*) {
            inline else => |source_payload, tag| {
                const TargetPayload = @FieldType(EventType, @tagName(tag));
                const target_payload_info = @typeInfo(TargetPayload);
                assert(target_payload_info == .void or target_payload_info == .@"struct");

                const target_payload: TargetPayload = switch (@typeInfo(TargetPayload)) {
                    .void => {},
                    .@"struct" => blk: {
                        var target_payload: TargetPayload = undefined;
                        inline for (std.meta.fields(TargetPayload)) |field| {
                            @field(target_payload, field.name) = @field(source_payload, field.name);
                        }
                        break :blk target_payload;
                    },
                    else => unreachable,
                };

                return @unionInit(EventType, @tagName(tag), target_payload);
            },
        };
    }
};

// ---------------------------------------------------------------------------
// EventTracing — tracks concurrent instances.
//
// Each event type has a cardinality = max concurrent instances.
// stack() computes a unique array index for each instance.
// Total array size = sum of all cardinalities (stack_count).
// ---------------------------------------------------------------------------

pub const EventTracing = union(enum) {
    tick,
    pipeline_stage: struct { slot: u8 },
    sidecar_call: struct { slot: u8 },
    storage_op: struct { slot: u8 },
    handle_lock_wait: struct { slot: u8 },
    wal_append,
    metrics_emit,

    pub fn aggregate_only(event: *const EventTracing) bool {
        return switch (event.*) {
            .tick => true,
            else => false,
        };
    }

    /// Compute unique stack position for this event instance.
    pub fn stack(event: *const EventTracing) u32 {
        switch (event.*) {
            inline .pipeline_stage,
            .sidecar_call,
            .storage_op,
            .handle_lock_wait,
            => |data, tag| {
                const event_tag: Event.Tag = @enumFromInt(@intFromEnum(tag));
                assert(data.slot < stack_limits.get(event_tag));
                const base = stack_bases.get(event_tag);
                return base + @as(u32, data.slot);
            },
            inline else => |data, tag| {
                const event_tag: Event.Tag = @enumFromInt(@intFromEnum(tag));
                comptime assert(@TypeOf(data) == void);
                comptime assert(stack_limits.get(event_tag) == 1);
                return comptime stack_bases.get(event_tag);
            },
        }
    }

    pub fn format(
        event: *const EventTracing,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;
        _ = options;
        switch (event.*) {
            inline else => |data| {
                if (@TypeOf(data) == void) return;
                try format_data(data, writer);
            },
        }
    }

    // -- Comptime stack layout --

    pub const slots_max = constants.pipeline_slots_max;

    pub const stack_limits = std.enums.EnumArray(Event.Tag, u32).init(.{
        .tick = 1,
        .pipeline_stage = slots_max,
        .sidecar_call = slots_max,
        .storage_op = slots_max,
        .handle_lock_wait = slots_max,
        .wal_append = 1,
        .metrics_emit = 1,
    });

    pub const stack_count = count: {
        var count: u32 = 0;
        for (std.enums.values(Event.Tag)) |event_type| {
            count += stack_limits.get(event_type);
        }
        break :count count;
    };

    pub const stack_bases = bases: {
        var bases = std.enums.EnumArray(Event.Tag, u32).initUndefined();
        var offset: u32 = 0;
        for (std.enums.values(Event.Tag)) |event_type| {
            bases.set(event_type, offset);
            offset += stack_limits.get(event_type);
        }
        break :bases bases;
    };
};

// ---------------------------------------------------------------------------
// EventTiming — aggregate statistics (min/max/sum/count).
//
// Different cardinality from EventTracing. Timing aggregates by
// WORK TYPE (stage, function), not by INSTANCE (slot).
//
// pipeline_stage timing distinguishes route vs prefetch vs handle.
// sidecar_call timing distinguishes route vs prefetch vs handle vs render.
// All slots' timings aggregate together.
// ---------------------------------------------------------------------------

pub const EventTiming = union(enum) {
    tick,
    pipeline_stage: struct { stage: Stage },
    sidecar_call: struct { function: CallFunction },
    storage_op,
    handle_lock_wait,
    wal_append,
    metrics_emit,

    pub fn slot(event: *const EventTiming) u32 {
        switch (event.*) {
            .pipeline_stage => |data| {
                return slot_bases.get(.pipeline_stage) + @as(u32, index_from_enum(data.stage));
            },
            .sidecar_call => |data| {
                return slot_bases.get(.sidecar_call) + @as(u32, index_from_enum(data.function));
            },
            inline else => |data, tag| {
                const event_tag: Event.Tag = @enumFromInt(@intFromEnum(tag));
                comptime assert(@TypeOf(data) == void);
                comptime assert(slot_limits.get(event_tag) == 1);
                return comptime slot_bases.get(event_tag);
            },
        }
    }

    pub fn format(
        event: *const EventTiming,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;
        _ = options;
        switch (event.*) {
            inline else => |data| {
                if (@TypeOf(data) == void) return;
                try format_data(data, writer);
            },
        }
    }

    pub const slot_limits = std.enums.EnumArray(Event.Tag, u32).init(.{
        .tick = 1,
        .pipeline_stage = enum_count(Stage),
        .sidecar_call = enum_count(CallFunction),
        .storage_op = 1,
        .handle_lock_wait = 1,
        .wal_append = 1,
        .metrics_emit = 1,
    });

    pub const slot_count = count: {
        var count: u32 = 0;
        for (std.enums.values(Event.Tag)) |event_type| {
            count += slot_limits.get(event_type);
        }
        break :count count;
    };

    pub const slot_bases = bases: {
        var bases = std.enums.EnumArray(Event.Tag, u32).initUndefined();
        var offset: u32 = 0;
        for (std.enums.values(Event.Tag)) |event_type| {
            bases.set(event_type, offset);
            offset += slot_limits.get(event_type);
        }
        break :bases bases;
    };
};

// ---------------------------------------------------------------------------
// EventMetric — gauges and counters.
//
// Same slot/base/count infrastructure as EventTiming.
// gauge(): last-set wins. count(): cumulative.
// Matches TB's trace/event.zig EventMetric.
// ---------------------------------------------------------------------------

pub const EventMetric = union(enum) {
    const Tag = std.meta.Tag(EventMetric);

    // Framework gauges — connection pool health.
    connections_active,
    connections_receiving,
    connections_ready,
    connections_sending,

    // Per-operation counters — one slot per Operation variant.
    // Exact cardinality from the domain enum, same as TB's
    // table_count_visible using enum_count(TreeEnum).
    requests_by_operation: struct { operation: Operation },

    // Per-status counters — one slot per Status variant.
    requests_by_status: struct { status: Status },

    // Ours (TB has no answer that is not a reply): every answer is HTTP
    // 200, so these are the only signal of the server giving up on
    // work. One slot per `CancelOutcome`, counted once per piece of work
    // when its slot is cancelled (`cancel_slot` in `server.zig`), and,
    // for a request, also when it is answered with the failure page
    // before it had a slot. `unmapped` is never counted: it is not a
    // failure page but the answer to a request the app does not serve,
    // the same as for a URL no route matches, which never takes a slot
    // and is not counted either; counting the one and not the other
    // would split one answer between two signals. An operation submitted
    // for a worker or a cron run has no route and no page, so `unmapped` and
    // `saved_not_shown` never come for them.
    requests_by_failure: struct { outcome: CancelOutcome },
    submitted_by_failure: struct { outcome: CancelOutcome },
    cron_runs_by_failure: struct { outcome: CancelOutcome },

    // Ours: live updates (`docs/internal/decision-live-updates.md`, "Counted"). The
    // streams open, a gauge set with the connection gauges
    // (`log_metrics`); the stream requests refused for no place, counted
    // at each refusal (`stream_open` in `server.zig`); the stream
    // requests that took a place and were not given their first page
    // (it failed, or the stream was ended first), told to ask again
    // (`stream_retry_respond`), not counted as refusals; the re-renders,
    // counted where each ends: a page sent, a page the same as the one
    // sent last (not sent), or none (failed: tried again after a
    // backoff). A re-render whose stream ended meanwhile is none of these.
    // The stream requests refused because their operation was paused after
    // a time limit, or because their cookie crossed a session change, not
    // counted as refusals for no place; the time limits of a stream's
    // render, each of which paused its operation; the streams ended
    // because their re-renders failed too often in a row, or because a
    // send of theirs was in progress too long.
    streams_open,
    streams_refused,
    streams_first_render_failed,
    stream_rerenders_sent,
    stream_rerenders_unchanged,
    stream_rerenders_failed,
    streams_refused_paused,
    streams_refused_session,
    stream_pauses,
    streams_ended_failing,
    streams_ended_send_overdue,

    // Ours: the failure record (`framework/failure_record.zig`). The
    // records written, those dropped past the bound of a tick
    // (`failure_records_per_tick_max`), and those whose write failed.
    failure_records_written,
    failure_records_dropped,
    failure_records_unwritten,

    // Ours: how far the time last given to a mutation is ahead of the
    // clock, in microseconds (`StateMachine.mutation_ahead_us`). About
    // zero, unless the clock was set back.
    mutation_time_ahead_us,

    pub const slot_limits = std.enums.EnumArray(Tag, u32).init(.{
        .connections_active = 1,
        .connections_receiving = 1,
        .connections_ready = 1,
        .connections_sending = 1,
        .requests_by_operation = enum_count(Operation),
        .requests_by_status = enum_count(Status),
        .requests_by_failure = enum_count(CancelOutcome),
        .submitted_by_failure = enum_count(CancelOutcome),
        .cron_runs_by_failure = enum_count(CancelOutcome),
        .streams_open = 1,
        .streams_refused = 1,
        .streams_first_render_failed = 1,
        .stream_rerenders_sent = 1,
        .stream_rerenders_unchanged = 1,
        .stream_rerenders_failed = 1,
        .streams_refused_paused = 1,
        .streams_refused_session = 1,
        .stream_pauses = 1,
        .streams_ended_failing = 1,
        .streams_ended_send_overdue = 1,
        .failure_records_written = 1,
        .failure_records_dropped = 1,
        .failure_records_unwritten = 1,
        .mutation_time_ahead_us = 1,
    });

    pub const slot_bases = array: {
        var array = std.enums.EnumArray(Tag, u32).initDefault(0, .{});
        var next: u32 = 0;
        for (std.enums.values(Tag)) |event_type| {
            array.set(event_type, next);
            next += slot_limits.get(event_type);
        }
        break :array array;
    };

    pub const slot_count = count: {
        var total: u32 = 0;
        for (std.enums.values(Tag)) |event_type| {
            total += slot_limits.get(event_type);
        }
        break :count total;
    };

    pub fn slot(event: *const EventMetric) u32 {
        switch (event.*) {
            inline .requests_by_operation => |data| {
                const offset = index_from_enum(data.operation);
                assert(offset < slot_limits.get(.requests_by_operation));
                return slot_bases.get(.requests_by_operation) + offset;
            },
            inline .requests_by_status => |data| {
                const offset = index_from_enum(data.status);
                assert(offset < slot_limits.get(.requests_by_status));
                return slot_bases.get(.requests_by_status) + offset;
            },
            // Ours: TB's grouping of the events that share a field
            // (`.table_count_visible, .table_count_visible_max`).
            inline .requests_by_failure,
            .submitted_by_failure,
            .cron_runs_by_failure,
            => |data| {
                const offset = index_from_enum(data.outcome);
                assert(offset < slot_limits.get(event.*));
                return slot_bases.get(event.*) + offset;
            },
            else => {
                return slot_bases.get(event.*);
            },
        }
    }
};

/// Format event data fields as "key=value" pairs. Enums use @tagName.
/// Copied from TB's trace/event.zig format_data.
pub fn format_data(
    data: anytype,
    writer: anytype,
) !void {
    const Data = @TypeOf(data);
    if (Data == void) return;

    const fields = std.meta.fields(Data);
    inline for (fields, 0..) |data_field, i| {
        assert(data_field.type == bool or
            @typeInfo(data_field.type) == .int or
            @typeInfo(data_field.type) == .@"enum" or
            @typeInfo(data_field.type) == .@"union");

        const data_field_value = @field(data, data_field.name);
        try writer.writeAll(data_field.name);
        try writer.writeByte('=');

        if (@typeInfo(data_field.type) == .@"enum" or
            @typeInfo(data_field.type) == .@"union")
        {
            try writer.print("{s}", .{@tagName(data_field_value)});
        } else {
            try writer.print("{}", .{data_field_value});
        }

        if (i != fields.len - 1) {
            try writer.writeByte(' ');
        }
    }
}

// ---------------------------------------------------------------------------
// EventTimingAggregate — accumulated timing values between emissions.
// ---------------------------------------------------------------------------

pub const EventTimingAggregate = struct {
    event: EventTiming,
    values: struct {
        duration_min: @import("stdx").Duration,
        duration_max: @import("stdx").Duration,
        duration_sum: @import("stdx").Duration,
        count: u64,
    },
};

// ---------------------------------------------------------------------------
// EventMetricAggregate — gauge/counter value between emissions.
// Matches TB's trace/event.zig EventMetricAggregate.
// ---------------------------------------------------------------------------

pub const EventMetricAggregate = struct {
    pub const ValueType = i65;

    event: EventMetric,
    value: ValueType,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "stack_count covers all events" {
    // stack_count should be the sum of all cardinalities.
    const expected = 1 + // tick
        EventTracing.slots_max + // pipeline_stage
        EventTracing.slots_max + // sidecar_call
        EventTracing.slots_max + // storage_op
        EventTracing.slots_max + // handle_lock_wait
        1 + // wal_append
        1; // metrics_emit
    try std.testing.expectEqual(expected, EventTracing.stack_count);
}

test "slot_count covers all timing variants" {
    const expected = 1 + // tick
        enum_count(Stage) + // pipeline_stage (count derived; see CommitStage)
        enum_count(CallFunction) + // sidecar_call (4 functions)
        1 + // storage_op
        1 + // handle_lock_wait
        1 + // wal_append
        1; // metrics_emit
    try std.testing.expectEqual(expected, EventTiming.slot_count);
}

test "stack positions are unique per event type" {
    const s0 = EventTracing.stack(&.{ .pipeline_stage = .{ .slot = 0 } });
    const c0 = EventTracing.stack(&.{ .sidecar_call = .{ .slot = 0 } });
    const q0 = EventTracing.stack(&.{ .storage_op = .{ .slot = 0 } });
    const tick = EventTracing.stack(&.{ .tick = {} });
    // Each event type occupies a different stack range.
    try std.testing.expect(s0 != c0);
    try std.testing.expect(c0 != q0);
    try std.testing.expect(s0 != tick);
    // Within a type, slot 0 gets the base position.
    if (EventTracing.slots_max > 1) {
        const s1 = EventTracing.stack(&.{ .pipeline_stage = .{ .slot = 1 } });
        try std.testing.expect(s0 != s1);
        try std.testing.expect(s1 != c0);
    }
}

test "timing slots aggregate by work type, not instance" {
    // Different slots → same timing slot (aggregate together)
    const t0 = EventTiming.slot(&.{ .pipeline_stage = .{ .stage = .prefetch } });
    // Same stage from a different slot should produce the same timing slot
    // (timing doesn't know about slots — only stages)
    const t1 = EventTiming.slot(&.{ .pipeline_stage = .{ .stage = .prefetch } });
    try std.testing.expectEqual(t0, t1);

    // Different stages → different timing slots
    const t2 = EventTiming.slot(&.{ .pipeline_stage = .{ .stage = .handle } });
    try std.testing.expect(t0 != t2);
}

test "Event.as converts to EventTracing" {
    const event = Event{ .pipeline_stage = .{ .stage = .prefetch, .slot = 2, .op = 5 } };
    const tracing = event.as(EventTracing);
    try std.testing.expectEqual(@as(u8, 2), tracing.pipeline_stage.slot);
}

test "Event.as converts to EventTiming" {
    const event = Event{ .pipeline_stage = .{ .stage = .prefetch, .slot = 2, .op = 5 } };
    const timing = event.as(EventTiming);
    try std.testing.expectEqual(Stage.prefetch, timing.pipeline_stage.stage);
}

test "aggregate_only: only tick" {
    try std.testing.expect(EventTracing.aggregate_only(&.{ .tick = {} }));
    try std.testing.expect(!EventTracing.aggregate_only(&.{ .pipeline_stage = .{ .slot = 0 } }));
    try std.testing.expect(!EventTracing.aggregate_only(&.{ .sidecar_call = .{ .slot = 0 } }));
}
