//! The reference app's handler dispatch: the framework's dispatch
//! (`framework/handler_dispatch.zig`), given this app's types and the
//! scanner's table of its native handlers.
//!
//! Its own file so that `state_machine.zig` and the fuzzers can reach a
//! handler's module without importing `app.zig`.

const message = @import("message.zig");
const state_machine = @import("state_machine.zig");
const handler_dispatch = @import("framework/handler_dispatch.zig");

pub const dispatch = handler_dispatch.HandlerDispatchType(
    message.Operation,
    message.Message,
    message.Status,
    state_machine.HandleResult,
    @import("generated/handlers.generated.zig").handler_imports,
);
