//! `HandlerDispatchType` over a table of native handlers as the scanner
//! writes it, each phase the function under its annotation: the
//! fixture in `testdata/binding/` (its `prelude.zig` says what is in
//! it). The functions have names of their own, not the phases', one
//! operation's are in four files, and one `[handle]` is skipped; what
//! runs is what the table binds.

const std = @import("std");
const handler = @import("handler.zig");
const handler_dispatch = @import("handler_dispatch.zig");
const worker = @import("worker.zig");
const binding = @import("testdata/binding/prelude.zig");
const pair = @import("testdata/binding/pair.zig");
const split = @import("testdata/binding/split_prefetch.zig");

const Dispatch = handler_dispatch.HandlerDispatchType(
    binding.Operation,
    binding.Message,
    binding.Status,
    binding.HandleResult,
    @import("testdata/binding/handlers.zig").handlers,
);

const fw: handler.FrameworkCtxType(binding.Identity) = .{
    .identity = .{ .visitor = 1, .user = 0, .is_new_visitor = false },
    .now = 0,
    .random = .{ .seed = @splat(0x5e) },
};

/// Phase 2 for one message, in a dispatch scope of its own (begun and
/// ended by the dispatch, which `worker.run_begin` asserts of the next
/// one); nothing in the fixture dispatches a worker.
fn execute(cache: Dispatch.PrefetchCache, message: binding.Message) !binding.HandleResult {
    var dispatches_buffer: [worker.section_max]u8 = undefined;
    var dispatches = worker.DispatchScope.init(&dispatches_buffer);
    const result = Dispatch.dispatch_execute(cache, message, fw, {}, &dispatches);
    try std.testing.expectEqual(@as(u8, 0), dispatches.count);
    try std.testing.expectEqual(@as(u32, 0), dispatches.len);
    return result;
}

test "binding: one operation's four functions, in four files" {
    var render_buffer: [64]u8 = undefined;
    const Split = Dispatch.HandlerType(.split);
    try std.testing.expect(!handler.handle_skipped(Split));

    try std.testing.expect(Split.route(.{}, &.{ 1, 2 }) == null);
    const message = Split.route(.{}, &.{21}).?;
    try std.testing.expectEqual(binding.Operation.split, message.operation);

    const cache = Dispatch.dispatch_prefetch({}, &message).?;
    try std.testing.expectEqual(binding.Operation.split, std.meta.activeTag(cache));
    try std.testing.expectEqual(@as(u128, 21), cache.split.amount);
    try std.testing.expectEqual(@as(u128, 42), cache.split.doubled);

    // What prefetch read reaches handle, in another file.
    const result = try execute(cache, message);
    try std.testing.expectEqual(binding.Status.ok, result.status);
    try std.testing.expectEqual(@as(u128, 42), result.seen);

    // And render, in a third.
    const page = Dispatch.dispatch_render(cache, .split, result.status, fw, &render_buffer, {});
    try std.testing.expectEqualStrings("<p>split 42</p>", page);

    // An amount of zero finds nothing.
    const message_zero = Split.route(.{}, &.{0}).?;
    try std.testing.expect(Dispatch.dispatch_prefetch({}, &message_zero) == null);
}

test "binding: two operations in one file, the second's handle skipped" {
    var render_buffer: [64]u8 = undefined;
    const PairA = Dispatch.HandlerType(.pair_a);
    const PairB = Dispatch.HandlerType(.pair_b);
    try std.testing.expect(!handler.handle_skipped(PairA));
    try std.testing.expect(handler.handle_skipped(PairB));

    // Each its own prefetch type in the cache.
    const Cache = Dispatch.PrefetchCache;
    try std.testing.expect(std.meta.FieldType(Cache, .pair_a) == pair.PairAPrefetch);
    try std.testing.expect(std.meta.FieldType(Cache, .pair_b) == pair.PairBPrefetch);
    try std.testing.expect(std.meta.FieldType(Cache, .split) == split.Prefetch);
    try std.testing.expect(std.meta.FieldType(Cache, .root) == void);

    const message_a = PairA.route(.{}, &.{}).?;
    const cache_a = Dispatch.dispatch_prefetch({}, &message_a).?;
    try std.testing.expectEqual(@as(u128, 0xa), cache_a.pair_a.key);
    const result_a = try execute(cache_a, message_a);
    try std.testing.expectEqual(binding.Status.ok, result_a.status);
    try std.testing.expectEqual(@as(u128, 0xa), result_a.seen);
    try std.testing.expectEqualStrings(
        "<p>pair a</p>",
        Dispatch.dispatch_render(cache_a, .pair_a, result_a.status, fw, &render_buffer, {}),
    );

    // The skipped handle answers `HandleResult{}`: nothing ran, and the
    // decoy `handle` in the same file, which panics, was not called.
    const message_b = PairB.route(.{}, &.{}).?;
    const cache_b = Dispatch.dispatch_prefetch({}, &message_b).?;
    try std.testing.expectEqual(@as(u128, 0xb), cache_b.pair_b.key);
    try std.testing.expect(cache_b.pair_b.flag);
    const result_b = try execute(cache_b, message_b);
    try std.testing.expectEqual(binding.Status.ok, result_b.status);
    try std.testing.expectEqual(@as(u128, 0), result_b.seen);
    try std.testing.expectEqualStrings(
        "<p>pair b</p>",
        Dispatch.dispatch_render(cache_b, .pair_b, result_b.status, fw, &render_buffer, {}),
    );
}

test "binding: an operation with no entry runs in the sidecar" {
    try std.testing.expect(Dispatch.is_sidecar_operation(.root));
    try std.testing.expect(Dispatch.HandlerType(.root) == void);
    try std.testing.expect(!Dispatch.is_sidecar_operation(.split));
    try std.testing.expect(!Dispatch.is_sidecar_operation(.pair_a));
    try std.testing.expect(!Dispatch.is_sidecar_operation(.pair_b));
    try std.testing.expect(!Dispatch.has_sidecar_handlers);

    // A message's body type is the one the bound render's Context
    // declares.
    try std.testing.expect(binding.Message.BodyType(.split) == u128);
    try std.testing.expect(binding.Message.BodyType(.pair_a) == void);
    try std.testing.expect(binding.Message.BodyType(.pair_b) == void);
    try std.testing.expect(binding.Message.BodyType(.root) == void);
}
