// Auto-generated from operations.json by annotation scanner — do not edit.
//
// The Operation enum is the single set of domain operations. Values are
// stable across builds (WAL compatibility). New operations are assigned
// the next available value by the scanner.

const std = @import("std");

pub const Operation = enum(u8) {
    root = 0,
    create_product = 1,
    get_product = 2,
    list_products = 3,
    update_product = 4,
    delete_product = 5,
    get_product_inventory = 6,
    create_collection = 7,
    get_collection = 8,
    list_collections = 9,
    delete_collection = 10,
    add_collection_member = 11,
    remove_collection_member = 12,
    transfer_inventory = 13,
    create_order = 14,
    get_order = 15,
    list_orders = 16,
    complete_order = 17,
    cancel_order = 18,
    search_products = 19,
    page_load_dashboard = 20,
    request_login_code = 21,
    verify_login_code = 22,
    logout = 23,
    page_load_login = 24,
    charge_payment = 25,
    process_image = 26,
    send_order_email = 27,
    list_items = 28,
    create_item = 29,

    /// Derived by the scanner from each [handle]: an operation is a
    /// read only when its handler cannot write or dispatch. An
    /// operation with no handler in the scan is a write.
    pub fn is_mutation(op: Operation) bool {
        return switch (op) {
            .root,
            .get_product,
            .list_products,
            .get_product_inventory,
            .get_collection,
            .list_collections,
            .get_order,
            .list_orders,
            .search_products,
            .page_load_dashboard,
            .logout,
            .page_load_login,
            => false,
            .create_product,
            .update_product,
            .delete_product,
            .create_collection,
            .delete_collection,
            .add_collection_member,
            .remove_collection_member,
            .transfer_inventory,
            .create_order,
            .complete_order,
            .cancel_order,
            .request_login_code,
            .verify_login_code,
            .charge_payment,
            .process_image,
            .send_order_email,
            .list_items,
            .create_item,
            => true,
        };
    }

    /// The operation completes a worker dispatch: it has a [worker]
    /// phase, and no route. A request never runs it. An operation
    /// with no handler in the scan is not known to be one.
    pub fn is_worker(op: Operation) bool {
        return switch (op) {
            .charge_payment,
            .process_image,
            .send_order_email,
            => true,
            .root,
            .create_product,
            .get_product,
            .list_products,
            .update_product,
            .delete_product,
            .get_product_inventory,
            .create_collection,
            .get_collection,
            .list_collections,
            .delete_collection,
            .add_collection_member,
            .remove_collection_member,
            .transfer_inventory,
            .create_order,
            .get_order,
            .list_orders,
            .complete_order,
            .cancel_order,
            .search_products,
            .page_load_dashboard,
            .request_login_code,
            .verify_login_code,
            .logout,
            .page_load_login,
            .list_items,
            .create_item,
            => false,
        };
    }

    pub fn from_string(name: []const u8) ?Operation {
        inline for (@typeInfo(Operation).@"enum".fields) |f| {
            if (std.mem.eql(u8, f.name, name)) return @enumFromInt(f.value);
        }
        return null;
    }
};

/// Every status a handler of this project returns, plus the framework's
/// own. A status crosses the wire as its name; the numbers are not
/// stored anywhere and may change between builds.
pub const Status = enum(u8) {
    ok = 1,
    storage_error = 2,
    code_expired = 3,
    failed = 4,
    insufficient_inventory = 5,
    invalid_code = 6,
    not_found = 7,
    order_not_pending = 8,
    version_conflict = 9,

    pub fn from_string(name: []const u8) ?Status {
        inline for (@typeInfo(Status).@"enum".fields) |f| {
            if (std.mem.eql(u8, f.name, name)) return @enumFromInt(f.value);
        }
        return null;
    }
};

/// Checksum of the registry above, as the scanner computed it from
/// operations.json. A sidecar reports the checksum of its registry
/// in READY and the server refuses a different one. protocol.zig
/// asserts at comptime that this equals the enum's own checksum.
pub const registry_checksum: u32 = 0xb3720915;
