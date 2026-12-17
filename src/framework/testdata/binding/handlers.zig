/// The project's native (Zig) handlers, by operation: each phase is the
/// function under its annotation. An operation that is not here runs in
/// the sidecar. The framework derives dispatch from this table.
pub const handlers = struct {
    pub const split = struct {
        pub const route = @import("split_route.zig").accept;
        pub const prefetch = @import("split_prefetch.zig").load;
        pub const handle = @import("split_handle.zig").commit;
        pub const render = @import("split_render.zig").page;
    };
    pub const pair_a = struct {
        pub const route = @import("pair.zig").pair_a_accept;
        pub const prefetch = @import("pair.zig").pair_a_load;
        pub const handle = @import("pair.zig").pair_a_commit;
        pub const render = @import("pair.zig").pair_a_page;
    };
    pub const pair_b = struct {
        pub const route = @import("pair.zig").pair_b_accept;
        pub const prefetch = @import("pair.zig").pair_b_load;
        pub const handle = null;
        pub const render = @import("pair.zig").pair_b_page;
    };
};
