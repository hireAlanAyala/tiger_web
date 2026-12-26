//! Mutation turn fuzzer: many read-modify-writes in flight at once,
//! through the real server, checked against a serial model.
//!
//! The rule under test (`docs/internal/decision-mutation-turn.md`): at
//! most one mutation is between reading its rows and committing its
//! writes. Were it broken, two read-modify-writes would read the same
//! rows and the second to commit would overwrite the first with values
//! computed from the old rows: every request answered ok, some updates
//! lost. And they commit in the order of the times they were given,
//! which each had before the first of its CALLs, while their first round
//! trips overlap and end in any order. `sidecar_answer_fuzz.zig` keeps one request in flight and
//! checks each answer is applied exactly, which a stale answer applied
//! exactly passes; this fuzzer is the randomized test of the rule.
//!
//! The setup. A whole server (`ServerType` over `SimIO`, SQLite in
//! memory, a write-ahead log on disk), in `tiger-fuzz-sidecar`, compiled
//! with the sidecar simulation's project. Up to seven clients (SimIO's
//! eight connections, less the sidecar's) send requests at once over
//! keep-alive connections, against two to eight accounts (rows of
//! `products`):
//!
//! - a transfer between two accounts on one round trip
//!   (`transfer_inventory`: the server runs its prefetch), which the
//!   sidecar may reroute to two (`create_order`);
//! - a transfer on two round trips (`POST /orders`, `create_order`,
//!   whose queries the sidecar declares), or a request the server cannot
//!   tell from one, whose `route` answers `list_products`: a read on a
//!   path a mutation has too, which is given a time and a place among the
//!   mutations and leaves it;
//! - a read of one account (`get_product_inventory`, one trip) or of
//!   all: on one trip (`GET /`, `page_load_dashboard`, whose products
//!   the server reads ahead), which the sidecar may reroute to
//!   `list_products` on two, or on two (`GET /products` with a query
//!   the server does not read, `list_products`, whose query the
//!   sidecar declares);
//! - the project's native handle (`cancel_order` in its read-modify-
//!   write mode, `sim_sidecar_project.zig`): one account's version plus
//!   one, read and written in one dispatch.
//!
//! The build gives this binary two pipeline slots (`sidecar_sim_options`
//! in `build.zig`): that bounds what is at the sidecar at once; the
//! other requests wait in the server's queues. Mutations wait for the
//! turn there, or in their slots, their first round trip over.
//!
//! The simulated sidecar answers each CALL after a random delay, the
//! CALLs due in one step in a random order, and computes each answer
//! from the rows that CALL carried: a transfer writes its source's
//! inventory less the quantity and its target's plus it, each version
//! plus one, and its own tag as who wrote the row (`description`). A
//! stale read makes a stale write.
//!
//! The oracle. The commit order is the write-ahead log's. The server
//! writes a mutation's entry inside its transaction, just before the
//! COMMIT, one transaction at a time, and recovery replays the log in
//! that order: it is the server's own record of what committed and in
//! what order, and nothing the fuzzer schedules makes it. (The commit
//! point itself, `commit_execute_writes`, is not observable from outside
//! the server without reaching into it.) Each entry names its request
//! by the tag its writes carry. The model re-runs that request's
//! function on the model's rows, and the entry's writes must be, byte
//! for byte, what that gives; then the model takes them. After every
//! step the database must equal the model, every account. A request
//! whose client was told it applied is in the log exactly once, and its
//! page shows the rows the model had just before it; one told nothing
//! changed is never in it. A refusal (insufficient inventory) and a read
//! show a state the model had between the request being sent and its
//! answer arriving. Independently of the model, the inventory summed
//! over the accounts never changes.
//!
//! Faults, each at a ratio drawn per seed, none for some seeds: a write
//! the database refuses, a handle that answers failure, a CALL never
//! answered (the response timeout ends the sidecar), the sidecar
//! process ending with requests in flight, a client that goes away with
//! its request in flight.
//!
//! Time (`docs/internal/decision-operation-time.md`). The server's clock
//! is set back and forward by up to an hour, with mutations in flight.
//! Each mutation the log commits has a time after the one before it
//! (to the microsecond, from its CALLs; the entry holds its second);
//! every CALL of one request carries one time; and a read's is a time
//! the clock showed, whatever the mutations' is, unless its path was a
//! mutation's too.
//!
//! Streams (`docs/internal/decision-live-updates.md`). Up to eight watchers, each
//! of a visitor of its own, keep a stream open on one account's read
//! (`get_product_inventory`, live in this project), and the sidecar's
//! page names the visitor its CALL carried. Every event a watcher is
//! sent must be the page of a state the model had, of its account, for
//! its visitor, no older than the state its last event showed (or, for
//! the first, than the model when it asked), and not the page its last
//! event was (an unchanged page is not sent). When the run is over and
//! nothing more commits, each watcher's last event must be the page of
//! the model's last state: a stream that missed a commit to its table
//! would still show an older one. A watcher may go away and come back;
//! a stream the server ends is opened again.
//!
//! The harness is four parts kept apart, so that another kind of
//! client can be added beside the requests: the clients (`Client`,
//! `Request`), the watchers (`Watcher`), the commit order (`CommitLog`,
//! read by `commits_take`) and the model (`Model`).

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const protocol = @import("framework/protocol.zig");
const constants = @import("framework/constants.zig");
const shm_process = @import("framework/shm_process.zig");
const sse = @import("framework/sse.zig");
const time_mod = @import("framework/time.zig");
const wal_mod = @import("framework/wal.zig");
const App = @import("app.zig");
const project = @import("project");
const sim_io = @import("sim_io.zig");
const SimIO = sim_io.SimIO;
const Trace = @import("trace.zig");

const Storage = App.Storage;
const Server = @import("framework/server.zig").ServerType(App, SimIO, Storage);
const StateMachine = App.StateMachineWithType(Storage);
const EntryHeader = wal_mod.EntryHeader;

const log = std.log.scoped(.fuzz);

/// Comptime: the checksum walks the operations' names.
const registry_checksum = protocol.registry_checksum(App.Operation);

const sidecar_client: usize = 0;
/// The clients that send requests: every SimIO client of large buffers
/// but the sidecar's, client `i` on connection `i + 1`.
const clients_max: u8 = SimIO.clients_large - 1;
const http_listen_fd: SimIO.fd_t = 1;
const sidecar_listen_fd: SimIO.fd_t = 2;

const accounts_max: u8 = 8;

/// The watchers: SimIO's clients of small buffers, from the first.
const watchers_max: u8 = 8;
const watcher_client_first: usize = SimIO.client_small_first;
/// The visitor every request's cookie names (SimIO's default cookie);
/// a watcher's is its own (`watcher_visitor`).
const request_visitor: u128 = 1;

/// What one request may take, in ticks, before the server is stuck: a
/// sidecar response timeout, which a CALL never answered waits out, and
/// as long again for the rest.
const request_ticks_max: u32 = 2 * constants.sidecar_response_timeout_ticks + 200;

/// The model's states kept, and the requests: rings. A request's window
/// (sent to answered, or abandoned to the last moment its commit can
/// come) is at most `request_ticks_max` ticks, in which at most
/// `clients_max` requests start and as many commit per tick (natives
/// commit inside a tick, one after another).
const history_max: u32 = 16_384;
const requests_max: u32 = 16_384;

comptime {
    assert(history_max > request_ticks_max * clients_max);
    assert(requests_max > request_ticks_max * clients_max);
    assert(accounts_max >= 2);
    assert(clients_max >= 2);
    assert(watcher_client_first + watchers_max <= SimIO.max_clients);
    assert(watchers_max <= constants.live_streams_max);
    assert(App.is_live(project.live_operation_account));
    assert(project.live_operation_account == .get_product_inventory);
}

/// The most data a RESULT carries.
const answer_max: u32 = Server.handle_answer_max;
/// The most bytes of a page this fuzzer makes: a read of every account.
const page_max = 1024;

// =====================================================================
// The accounts, and the functions both the sidecar and the model run.
// =====================================================================

/// An account: a row of `products`, as far as this fuzzer reads and
/// writes it. Its id is `account_id(index)`.
const Account = struct {
    inventory: i64,
    version: i64,
    /// The tag of the request that wrote the row last; zero before any
    /// did (`description` is empty).
    writer: u64,
};

const Accounts = [accounts_max]Account;

/// An account read from a row: which one, and what it holds.
const AccountRow = struct { index: u8, account: Account };

/// The high 64 bits, as the native handle's read-modify-write mode
/// takes an id apart (`project.native_rmw_tag_mask`).
fn account_id(index: u8) u128 {
    assert(index < accounts_max);
    return @as(u128, index + 1) << 64;
}

fn account_index(id: u128) u8 {
    assert(id & project.native_rmw_tag_mask == 0);
    const number = id >> 64;
    assert(number >= 1);
    assert(number <= accounts_max);
    return @intCast(number - 1);
}

const Transfer = struct { source: u8, target: u8, quantity: u32 };

/// What a transfer does with the two rows it read: refused, or the two
/// rows it writes.
const TransferResult = union(enum) {
    insufficient,
    applied: struct { source: Account, target: Account },
};

/// The transfer, as the example's handler is: the simulated sidecar
/// runs it on the rows a CALL carried, the model on its own.
fn transfer_run(tag: u64, transfer: Transfer, source: Account, target: Account) TransferResult {
    assert(tag != 0);
    assert(transfer.source != transfer.target);
    assert(transfer.quantity > 0);
    assert(source.inventory >= 0);
    assert(target.inventory >= 0);
    if (source.inventory < transfer.quantity) return .insufficient;
    return .{ .applied = .{
        .source = .{
            .inventory = source.inventory - transfer.quantity,
            .version = source.version + 1,
            .writer = tag,
        },
        .target = .{
            .inventory = target.inventory + transfer.quantity,
            .version = target.version + 1,
            .writer = tag,
        },
    } };
}

/// The native handle's function (`sim_sidecar_project.zig`), as the
/// model runs it.
fn native_run(tag: u64, account: Account) Account {
    assert(tag != 0);
    assert(account.version >= 1);
    return .{ .inventory = account.inventory, .version = account.version + 1, .writer = tag };
}

const transfer_sql = "UPDATE products SET inventory = ?2, version = ?3, description = ?4 " ++
    "WHERE id = ?1";
/// What every query of an account reads: the example's prefetch of a
/// product (`transfer_inventory`'s, which the server runs for one trip).
const account_sql = "SELECT id, name, description, price_cents, inventory, version, active " ++
    "FROM products WHERE id = ?1";
/// Every account, as the example's `list_products` reads them for
/// `?q=a`: every account's name ("account") holds it.
const accounts_sql = "SELECT id, name, description, price_cents, inventory, version, active " ++
    "FROM products WHERE ?1 = '' OR (active = 1 AND name LIKE '%' || ?1 || '%') " ++
    "ORDER BY id LIMIT 50";
const accounts_query = "a";
/// A read of every account on two trips: `list_products` reads its `q`
/// on one trip, but not from a query that is not ASCII
/// (`framework/query_string.zig`), so a byte that is not keeps it on
/// two. The sidecar's `route` still finds `q=a` in it.
const accounts_path = "/products?q=" ++ accounts_query ++ "&\xc3\xa9";
/// A write the database refuses: `login_codes` holds this email from
/// the start.
const taken_sql = "INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, 1)";
const taken_email = "taken";

/// An applied transfer's writes, as a handle answer carries them and
/// the log records them (the two formats are one: `execute_raw`).
fn transfer_writes_encode(
    encoder: *Encoder,
    transfer: Transfer,
    source: Account,
    target: Account,
) void {
    assert(source.writer == target.writer);
    for ([_]AccountRow{
        .{ .index = transfer.source, .account = source },
        .{ .index = transfer.target, .account = target },
    }) |row| {
        encoder.int(u16, transfer_sql.len);
        encoder.bytes(transfer_sql);
        encoder.int(u8, 4);
        encoder.value_hex(account_id(row.index));
        encoder.value_integer(row.account.inventory);
        encoder.value_integer(row.account.version);
        encoder.value_hex(row.account.writer);
    }
}

/// The native handle's write, as `WriteView.execute` records it.
fn native_write_encode(encoder: *Encoder, index: u8, account: Account) void {
    const sql = project.native_rmw_sql;
    encoder.int(u16, sql.len);
    encoder.bytes(sql);
    encoder.int(u8, 3);
    encoder.value_hex(account_id(index));
    encoder.value_integer(account.version);
    encoder.value_hex(account.writer);
}

/// A transfer's page: its tag, what it did, and the two rows it read.
fn transfer_page(
    buffer: *[page_max]u8,
    tag: u64,
    source: Account,
    target: Account,
    result: TransferResult,
) []const u8 {
    const status = switch (result) {
        .insufficient => "insufficient",
        .applied => "applied",
    };
    return std.fmt.bufPrint(buffer, "<div>transfer {x:0>16} {s} {d}.{d}.{x} {d}.{d}.{x}</div>", .{
        tag,
        status,
        source.inventory,
        source.version,
        source.writer,
        target.inventory,
        target.version,
        target.writer,
    }) catch unreachable;
}

/// A read's page: the visitor its CALL named, and each account it read.
fn read_page(buffer: *[page_max]u8, visitor: u128, rows: []const AccountRow) []const u8 {
    assert(visitor != 0);
    assert(rows.len > 0);
    assert(rows.len <= accounts_max);
    var stream = std.io.fixedBufferStream(buffer);
    const writer = stream.writer();
    writer.print("<div>{x}|", .{visitor}) catch unreachable;
    for (rows) |row| {
        writer.print("{d}:{d}.{d}.{x};", .{
            row.index,
            row.account.inventory,
            row.account.version,
            row.account.writer,
        }) catch unreachable;
    }
    writer.writeAll("</div>") catch unreachable;
    return stream.getWritten();
}

/// The native render's page (`sim_sidecar_project.zig`).
fn native_page(buffer: *[page_max]u8, tag: u64, version_read: i64) []const u8 {
    const page = buffer[0..project.native_rmw_page_len];
    const head = project.native_rmw_page_head;
    stdx.copy_disjoint(.exact, u8, page[0..head.len], head);
    stdx.write_uuid_to_buf(page[head.len..][0..32], tag);
    page[head.len + 32] = ' ';
    stdx.write_uuid_to_buf(page[head.len + 33 ..][0..32], @as(u128, @intCast(version_read)));
    stdx.copy_disjoint(.exact, u8, page[head.len + 65 ..], "</div>");
    return page;
}

const Encoder = struct {
    buffer: []u8,
    len: u32 = 0,

    fn int(encoder: *Encoder, comptime T: type, value: T) void {
        std.mem.writeInt(T, encoder.buffer[encoder.len..][0..@sizeOf(T)], value, .big);
        encoder.len += @sizeOf(T);
    }

    fn bytes(encoder: *Encoder, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, encoder.buffer[encoder.len..][0..value.len], value);
        encoder.len += @intCast(value.len);
    }

    /// A parameter as the row format writes it: its tag, then its
    /// bytes, an integer little-endian (`protocol.read_value`).
    fn value_integer(encoder: *Encoder, value: i64) void {
        encoder.int(u8, @intFromEnum(protocol.TypeTag.integer));
        std.mem.writeInt(i64, encoder.buffer[encoder.len..][0..8], value, .little);
        encoder.len += 8;
    }

    fn value_text(encoder: *Encoder, text: []const u8) void {
        encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
        encoder.int(u16, @intCast(text.len));
        encoder.bytes(text);
    }

    /// 32 lowercase hex digits, as the server gives a sidecar an id.
    fn value_hex(encoder: *Encoder, value: u128) void {
        var hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&hex, value);
        encoder.value_text(&hex);
    }

    fn written(encoder: *const Encoder) []const u8 {
        return encoder.buffer[0..encoder.len];
    }
};

// =====================================================================
// The model: the accounts after each commit, in the log's order.
// =====================================================================

const Model = struct {
    accounts_count: u8,
    /// The accounts after each commit: commit `c`'s in `states[c %
    /// history_max]`, the start's as commit zero.
    states: []Accounts,
    commits: u64,
    /// The inventory summed over the accounts, at the start.
    inventory_total: i64,

    fn state(model: *const Model, commit: u64) *const Accounts {
        assert(commit <= model.commits);
        assert(model.commits - commit < history_max);
        return &model.states[commit % history_max];
    }

    fn current(model: *const Model) *const Accounts {
        return model.state(model.commits);
    }

    fn commit_append(model: *Model, accounts: *const Accounts) void {
        var total: i64 = 0;
        for (accounts[0..model.accounts_count]) |account| {
            assert(account.inventory >= 0);
            assert(account.version >= 1);
            total += account.inventory;
        }
        // A transfer moves inventory; nothing makes or takes any.
        assert(total == model.inventory_total);
        model.commits += 1;
        model.states[model.commits % history_max] = accounts.*;
    }
};

// =====================================================================
// The commit order: the log, read as the server appends it.
// =====================================================================

const CommitLog = struct {
    /// The log, opened to read what the server appends (the server's
    /// descriptor is write-only).
    fd: std.posix.fd_t,
    /// Where the next entry starts: past the ones taken.
    offset: u64,
    entry: []u8,

    /// The next entry the server appended, whole; null when there is
    /// none. The server appends an entry in one write before it returns
    /// to the tick, so an entry is never seen in part.
    fn next(commit_log: *CommitLog) ?[]const u8 {
        const stat = std.posix.fstat(commit_log.fd) catch unreachable;
        const size: u64 = @intCast(stat.size);
        assert(size >= commit_log.offset);
        if (size == commit_log.offset) return null;
        assert(size - commit_log.offset >= @sizeOf(EntryHeader));
        var header_bytes: [@sizeOf(EntryHeader)]u8 = undefined;
        const header_read = std.posix.pread(commit_log.fd, &header_bytes, commit_log.offset) catch
            unreachable;
        assert(header_read == header_bytes.len);
        const header = std.mem.bytesToValue(EntryHeader, &header_bytes);
        assert(header.entry_len >= @sizeOf(EntryHeader));
        assert(header.entry_len <= commit_log.entry.len);
        assert(commit_log.offset + header.entry_len <= size);
        const entry = commit_log.entry[0..header.entry_len];
        const read = std.posix.pread(commit_log.fd, entry, commit_log.offset) catch unreachable;
        assert(read == entry.len);
        commit_log.offset += entry.len;
        return entry;
    }
};

// =====================================================================
// Requests and clients.
// =====================================================================

const RequestKind = enum {
    transfer_one_trip,
    transfer_two_trips,
    read_one,
    read_all_one_trip,
    read_all_two_trips,
    /// Of all, on two round trips, sent as a two-trip transfer is.
    read_all_shared_path,
    native,

    fn mutation(kind: RequestKind) bool {
        return switch (kind) {
            .transfer_one_trip, .transfer_two_trips, .native => true,
            .read_one,
            .read_all_one_trip,
            .read_all_two_trips,
            .read_all_shared_path,
            => false,
        };
    }

    fn transfer(kind: RequestKind) bool {
        return kind == .transfer_one_trip or kind == .transfer_two_trips;
    }
};

const clock_max = 4096;
comptime {
    assert(clock_max > request_ticks_max + 64);
}

const Request = struct {
    tag: u64,
    kind: RequestKind,
    /// A transfer's.
    transfer: Transfer,
    /// A read of one account's, and a native handle's.
    account: u8,
    /// The model's commits when the request was sent: no state it can
    /// show is older.
    commits_sent: u64,
    /// The commit that applied it, once the log has it.
    commit: ?u64 = null,
    state: State = .in_flight,
    /// The tick its client went away, while `.abandoned`.
    abandoned_tick: u64 = 0,
    /// The sidecar answered its one trip `rerouted`: it commits as
    /// `create_order`.
    rerouted: bool = false,
    /// The time its CALLs carried, once one was seen: a transfer's.
    now_us: ?i64 = null,

    const State = enum {
        in_flight,
        /// Its client went away before the answer: it may commit or not.
        abandoned,
        /// Told its writes committed (its page, or "saved, not shown").
        answered_applied,
        /// Told it read, or refused, and changed nothing.
        answered_unchanged,
        /// Given the failure page that says nothing was changed.
        answered_nothing,
    };

    /// The body a transfer sends: its tag, which every CALL of it
    /// carries to the sidecar (as the request body on one trip, as the
    /// route result's body on two).
    const body_head = "{\"tag\":\"";
    const body_tail = "\"}";
    const body_len = body_head.len + 32 + body_tail.len;

    fn body(request: *const Request, buffer: *[body_len]u8) []const u8 {
        stdx.copy_disjoint(.exact, u8, buffer[0..body_head.len], body_head);
        stdx.write_uuid_to_buf(buffer[body_head.len..][0..32], request.tag);
        stdx.copy_disjoint(.exact, u8, buffer[body_head.len + 32 ..], body_tail);
        return buffer;
    }
};

const Client = struct {
    state: enum { connecting, idle, waiting },
    /// The request in flight, while `.waiting`.
    tag: u64,
    sent_tick: u64,
};

/// A browser tab that keeps a stream open on one account.
const Watcher = struct {
    state: enum {
        connecting,
        /// Asked for the stream; nothing read yet.
        opening,
        /// The stream's headers read: its events follow.
        open,
    },
    account: u8,
    /// The oldest state its next event may show: the model's commits
    /// when it asked for the stream, then the first state (from there)
    /// whose page its last event was.
    floor: u64,
    /// Events of the stream now open.
    events: u64,
    page: [page_max]u8,
    page_len: u32,
    /// The terminating chunk of the stream now open was read.
    ended_whole: bool,
};

fn watcher_visitor(index: u8) u128 {
    assert(index < watchers_max);
    return 0x5700 + @as(u128, index);
}

// =====================================================================
// What a seed chooses.
// =====================================================================

const Swarm = struct {
    request: PRNG.EnumWeightsType(RequestKind),
    clients_count: u8,
    watchers_count: u8,
    accounts_count: u8,
    quantity_max: u32,
    /// The most ticks a CALL waits for its answer.
    delay_ticks_max: u32,
    /// How often an idle client sends its next request, each step.
    send: PRNG.Ratio,
    /// Of a transfer's answer that writes: a third write, refused.
    write_fails: PRNG.Ratio,
    /// Of an answer: the failure flag, the handler threw.
    handle_fails: PRNG.Ratio,
    /// Of a one-trip transfer's or a read of all: answered `rerouted`.
    reroute: PRNG.Ratio,
    /// Of a CALL: never answered. The response timeout ends the
    /// sidecar; each costs 500 ticks, so it stays rare.
    call_silent: PRNG.Ratio,
    /// Each step: the sidecar process ends, another starts.
    sidecar_restart: PRNG.Ratio,
    /// Each step: a client with a request in flight goes away.
    client_leaves: PRNG.Ratio,
    /// Each step: the wall clock is set to another time.
    clock_step: PRNG.Ratio,

    fn init(prng: *PRNG) Swarm {
        var request = fuzz.random_enum_weights(prng, RequestKind);
        // The mutations whose rows a sidecar reads: without them the
        // rule is never tested.
        if (request.transfer_one_trip + request.transfer_two_trips == 0) {
            request.transfer_one_trip = 50;
        }
        return .{
            .request = request,
            .clients_count = prng.range_inclusive(u8, 2, clients_max),
            .watchers_count = prng.int_inclusive(u8, watchers_max),
            .accounts_count = prng.range_inclusive(u8, 2, accounts_max),
            .quantity_max = prng.range_inclusive(u32, 1, 10),
            .delay_ticks_max = ([_]u32{ 0, 1, 4, 20 })[prng.int_inclusive(u8, 3)],
            .send = ratio_choose(prng, .{ 1, 2, 10 }),
            .write_fails = fault_choose(prng, .{ 20, 4 }),
            .handle_fails = fault_choose(prng, .{ 20, 4 }),
            .reroute = if (prng.boolean()) PRNG.ratio(1, 4) else fault_choose(prng, .{ 2, 1 }),
            .call_silent = fault_choose(prng, .{ 2_000, 300 }),
            .sidecar_restart = fault_choose(prng, .{ 2_000, 300 }),
            .client_leaves = fault_choose(prng, .{ 500, 50 }),
            .clock_step = fault_choose(prng, .{ 200, 10 }),
        };
    }
};

/// One in one of these.
fn ratio_choose(prng: *PRNG, denominators: [3]u64) PRNG.Ratio {
    return PRNG.ratio(1, denominators[prng.int_inclusive(u8, 2)]);
}

/// None for a third of seeds, else rare or often.
fn fault_choose(prng: *PRNG, denominators: [2]u64) PRNG.Ratio {
    return switch (prng.int_inclusive(u8, 2)) {
        0 => PRNG.Ratio.zero(),
        1 => PRNG.ratio(1, denominators[0]),
        2 => PRNG.ratio(1, denominators[1]),
        else => unreachable,
    };
}

const Stats = struct {
    requests: u64 = 0,
    /// Answered, or abandoned: the events of a run.
    done: u64 = 0,
    commits_transfer: u64 = 0,
    commits_native: u64 = 0,
    refusals: u64 = 0,
    reads: u64 = 0,
    nothing_applied: u64 = 0,
    failed: u64 = 0,
    saved_not_shown: u64 = 0,
    abandoned: u64 = 0,
    reroutes: u64 = 0,
    handle_failures: u64 = 0,
    write_failures: u64 = 0,
    calls_silent: u64 = 0,
    sidecar_restarts: u64 = 0,
    kills: u64 = 0,
    /// Steps that ended with a mutation waiting for the turn, in its
    /// slot or before it has one: the turn was contended, and the rule
    /// had something to exclude.
    turn_waits: u64 = 0,
    /// Steps that ended with the first round trips of two or more
    /// mutations out at once.
    first_trips_overlap: u64 = 0,
    /// Steps that ended with both pipeline slots busy.
    slots_full: u64 = 0,
    streams_opened: u64 = 0,
    /// Told to ask again: the first render failed, or the stream was
    /// ended before its first page was sent.
    streams_retried: u64 = 0,
    /// Ended by the server while open (its lifetime).
    streams_ended: u64 = 0,
    stream_events: u64 = 0,
    watcher_leaves: u64 = 0,
    clock_steps: u64 = 0,
    /// Transfers committed at a time the clock had not reached.
    commits_ahead: u64 = 0,
};

/// A CALL the sidecar has seen and not answered yet: one per slot.
const PendingCall = struct { assignment: u64, due_tick: u64, silent: bool };

const Env = struct {
    allocator: std.mem.Allocator,
    prng: PRNG,
    swarm: Swarm,

    io: SimIO,
    time_sim: time_mod.TimeSim,
    storage: Storage,
    sm: StateMachine,
    tracer: Trace.Tracer,
    wal: App.Wal,
    server: Server,

    commit_log: CommitLog,
    model: Model,
    requests: []Request,
    tag_next: u64,
    clients: [clients_max]Client,
    watchers: [watchers_max]Watcher,

    /// The simulated sidecar process: its id, the last CALL it saw in
    /// each slot, and the one it has yet to answer there.
    process: u64,
    holders: [Server.pipeline_slots_max]shm_process.Holder,
    pending: [Server.pipeline_slots_max]?PendingCall,
    /// The process's own copy of the CALL it reads: never shared memory.
    call_buf: [protocol.frame_max]u8,

    /// Ticks since the start: the fuzzer's clock.
    ticks: u64,
    /// The wall clock's readings by the server, one a tick: a ring, by
    /// `ticks`, longer than a CALL is out.
    clock: [clock_max]i64,
    /// The time of the last mutation the log committed, or the least it
    /// can have been (a native one's CALL is not seen).
    mutation_last_us: i64,
    answer: []u8,
    expected: []u8,
    stats: Stats,

    dir_buf: [paths.path_max]u8,
    dir_len: usize,
    wal_path_buf: [160]u8,
};

const FuzzArgs = fuzz.FuzzArgs;

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 2_000;

    const env = try allocator.create(Env);
    defer allocator.destroy(env);

    try env_init(env, allocator, args.seed);
    defer env_deinit(env);

    sidecar_connect(env);
    while (env.stats.done < events_max) step(env, true);
    finish(env);

    const stats = &env.stats;
    log.info("mutation turn fuzz: clients={d} accounts={d} requests={d} done={d} " ++
        "commits_transfer={d} commits_native={d} refusals={d} reads={d} " ++
        "nothing_applied={d} failed={d} saved_not_shown={d} abandoned={d} reroutes={d} " ++
        "handle_failures={d} write_failures={d} calls_silent={d} sidecar_restarts={d} " ++
        "kills={d} turn_waits={d} first_trips_overlap={d} slots_full={d}", .{
        env.swarm.clients_count, env.swarm.accounts_count,  stats.requests,
        stats.done,              stats.commits_transfer,    stats.commits_native,
        stats.refusals,          stats.reads,               stats.nothing_applied,
        stats.failed,            stats.saved_not_shown,     stats.abandoned,
        stats.reroutes,          stats.handle_failures,     stats.write_failures,
        stats.calls_silent,      stats.sidecar_restarts,    stats.kills,
        stats.turn_waits,        stats.first_trips_overlap, stats.slots_full,
    });
    log.info("mutation turn fuzz: watchers={d} streams_opened={d} streams_retried={d} " ++
        "streams_ended={d} stream_events={d} watcher_leaves={d}", .{
        env.swarm.watchers_count, stats.streams_opened, stats.streams_retried,
        stats.streams_ended,      stats.stream_events,  stats.watcher_leaves,
    });
    log.info("mutation turn fuzz: clock_steps={d} commits_ahead={d} ahead_us={d}", .{
        stats.clock_steps,
        stats.commits_ahead,
        env.sm.mutation_ahead_us(),
    });
    const weights = env.swarm.request;
    log.info("mutation turn fuzz: weights transfer_one_trip={d} transfer_two_trips={d} " ++
        "read_one={d} read_all_one_trip={d} read_all_two_trips={d} " ++
        "read_all_shared_path={d} native={d}", .{
        weights.transfer_one_trip, weights.transfer_two_trips, weights.read_one,
        weights.read_all_one_trip, weights.read_all_two_trips, weights.read_all_shared_path,
        weights.native,
    });
    assert(stats.done >= events_max);
    // First trips of mutations overlap: a server that sent one only when
    // the last was over would pass every check above. Asked of a seed
    // that sends enough of them at once.
    const first_trip_weight = weights.transfer_two_trips + weights.read_all_shared_path;
    if (events_max >= 2_000 and env.swarm.clients_count >= 4 and
        env.swarm.delay_ticks_max >= 4 and first_trip_weight >= 50)
    {
        assert(stats.first_trips_overlap > 0);
    }
    assert(stats.commits_transfer + stats.commits_native == env.model.commits);
    // Crons' runs commit too, and log nothing here.
    assert(env.sm.mutation_committed_us >= env.mutation_last_us);
    assert(env.sm.mutation_issued_us >= env.sm.mutation_committed_us);
}

fn env_init(env: *Env, allocator: std.mem.Allocator, seed: u64) !void {
    env.allocator = allocator;
    env.prng = PRNG.from_seed(seed);
    env.swarm = Swarm.init(&env.prng);
    env.tag_next = 1;
    env.process = 0x7100;
    env.holders = @splat(.{});
    env.pending = @splat(null);
    env.ticks = 0;
    env.mutation_last_us = 0;
    env.stats = .{};
    for (&env.clients) |*client| client.* = .{ .state = .connecting, .tag = 0, .sent_tick = 0 };
    for (&env.watchers, 0..) |*watcher, index| watcher.* = .{
        .state = .connecting,
        .account = @intCast(index % env.swarm.accounts_count),
        .floor = 0,
        .events = 0,
        .page = undefined,
        .page_len = 0,
        .ended_whole = false,
    };

    env.answer = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.answer);
    env.expected = try allocator.alloc(u8, wal_mod.body_max);
    errdefer allocator.free(env.expected);
    env.requests = try allocator.alloc(Request, requests_max);
    errdefer allocator.free(env.requests);
    for (env.requests) |*request| request.tag = 0;
    env.model = .{
        .accounts_count = env.swarm.accounts_count,
        .states = try allocator.alloc(Accounts, history_max),
        .commits = 0,
        .inventory_total = 0,
    };
    errdefer allocator.free(env.model.states);
    env.commit_log.entry = try allocator.alloc(u8, @sizeOf(EntryHeader) + wal_mod.body_max);
    errdefer allocator.free(env.commit_log.entry);

    // The native handle reads and writes an account; it dispatches no
    // worker. Put back in `env_deinit`.
    project.native_script.read_modify_write = true;
    project.native_script.dispatch_count = 0;

    try server_init(env, seed);
}

fn server_init(env: *Env, seed: u64) !void {
    const dir = paths.temporary_seeded(&env.dir_buf, "mutation_turn_fuzz", seed, "");
    env.dir_len = dir.len;
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    const wal_path = try std.fmt.bufPrintZ(&env.wal_path_buf, "{s}/app.db.wal", .{dir});

    env.storage = try Storage.init(":memory:");
    accounts_init(env);

    env.io.init_in_place(env.prng.int(u64));
    env.io.send_now_fault_probability = PRNG.ratio(env.prng.int_inclusive(u64, 3), 4);
    env.time_sim = time_mod.init_time(.{});
    env.sm = StateMachine.init(&env.storage, 0, sim_io.test_key);
    env.tracer = try Trace.Tracer.init(env.allocator, env.time_sim.time(), .{});

    var pending_index = App.Wal.PendingIndex{};
    env.wal = try App.Wal.open(wal_path, &pending_index, &env.storage, env.prng.int(u128) | 1);
    env.commit_log.fd = try std.posix.open(wal_path, .{ .ACCMODE = .RDONLY }, 0);
    // Past the log's root: every entry from here on is a commit.
    env.commit_log.offset = @intCast((try std.posix.fstat(env.commit_log.fd)).size);
    env.server = try Server.init(
        env.allocator,
        &env.io,
        &env.sm,
        &env.tracer,
        http_listen_fd,
        env.time_sim.time(),
        &env.wal,
        pending_index,
    );
    env.server.wire_connections();
    try env.server.wire_sidecar_test(env.allocator);
    env.server.sidecar_bus.listen_fd = sidecar_listen_fd;
    // The fuzzer is the server's owner: it tells the server of each
    // sidecar process it starts (in `sidecar_connect`), and the server
    // pairs no other, and asks its kill by its id.
    Server.Processes.supervised_enable(&env.server);
    for (0..env.swarm.clients_count) |index| {
        env.io.connect_client(index + 1, http_listen_fd);
    }
    for (0..env.swarm.watchers_count) |index| {
        env.io.connect_client(watcher_client_first + index, http_listen_fd);
    }
}

/// The accounts, each with some inventory, and the row whose email a
/// write that fails inserts again.
fn accounts_init(env: *Env) void {
    const states = env.model.states;
    for (0..accounts_max) |index| {
        states[0][index] = .{ .inventory = 0, .version = 1, .writer = 0 };
    }
    for (0..env.model.accounts_count) |index| {
        const inventory: i64 = env.prng.range_inclusive(u8, 1, 20);
        states[0][index].inventory = inventory;
        env.model.inventory_total += inventory;
        var id_hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&id_hex, account_id(@intCast(index)));
        assert(env.storage.execute(
            "INSERT INTO products (id, name, inventory) VALUES (?1, 'account', ?2);",
            .{ @as([]const u8, &id_hex), inventory },
        ));
    }
    const taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('taken', 'x', 1);";
    assert(env.storage.execute(taken, .{}));
}

fn env_deinit(env: *Env) void {
    project.native_script.reset();
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    for (0..request_ticks_max) |_| {
        if (bus_connections_closed(env)) break;
        tick(env);
    } else @panic("mutation turn fuzz: the sidecar's connection did not close");
    env.server.deinit(env.allocator);
    env.tracer.deinit(env.allocator);
    std.posix.close(env.commit_log.fd);
    env.wal.deinit();
    env.storage.deinit();
    std.fs.cwd().deleteTree(env.dir_buf[0..env.dir_len]) catch {};
    env.allocator.free(env.commit_log.entry);
    env.allocator.free(env.model.states);
    env.allocator.free(env.requests);
    env.allocator.free(env.expected);
    env.allocator.free(env.answer);
}

// =====================================================================
// The driver.
// =====================================================================

/// One tick of the server, then everything the fuzzer does in it: the
/// log's new entries against the model, the database against the model,
/// the responses against both, faults, the sidecar's answers, and the
/// next requests. Entries are taken before responses: a request's entry
/// is written before its response is sent.
fn step(env: *Env, send: bool) void {
    tick(env);
    sidecar_ensure(env);
    commits_take(env);
    database_check(env);
    clients_poll(env);
    watchers_poll(env);
    faults_maybe(env);
    calls_take(env);
    calls_answer(env);
    if (send) clients_send(env);
    stats_sample(env);
}

fn tick(env: *Env) void {
    env.server.tick();
    kills_take(env);
    env.io.run_for_ns(constants.tick_ms * std.time.ns_per_ms);
    kills_take(env);
    env.clock[env.ticks % clock_max] = env.sm.now_us;
    env.ticks += 1;
}

/// Take the kills the server asked for, as main.zig does: each of the
/// one sidecar process there is (it gave up waiting for an answer).
fn kills_take(env: *Env) void {
    const process = env.server.sidecar_kill_take() orelse return;
    assert(process == env.process);
    assert(env.server.sidecar_kill_take() == null);
    env.stats.kills += 1;
}

/// Every request answered, or abandoned and past the time it could
/// commit; the database is the model's last state.
fn finish(env: *Env) void {
    for (0..4 * request_ticks_max) |_| {
        if (clients_settled(env)) break;
        step(env, false);
    } else @panic("mutation turn fuzz: the requests in flight did not finish");
    // An abandoned request can still commit until its slot is done.
    for (0..request_ticks_max + 1) |_| step(env, false);
    // A cron may be running: it ends within a CALL's timeout.
    for (0..request_ticks_max) |_| {
        if (pipeline_idle(env)) break;
        step(env, false);
    } else @panic("mutation turn fuzz: the pipeline did not empty");
    assert(clients_settled(env));
    assert(env.server.mutation_turn == null);
    assert(env.server.mutation_queue.count == 0);
    assert(env.server.mutation_waiting_head == null);
    for (env.requests) |*request| {
        if (request.tag == 0) continue;
        assert(request.state != .in_flight);
        if (request.state == .answered_applied) assert(request.commit != null);
        if (request.state == .answered_nothing) assert(request.commit == null);
        if (request.state == .answered_unchanged) assert(request.commit == null);
    }
    watchers_quiet_check(env);
}

fn pipeline_idle(env: *const Env) bool {
    for (env.server.pipeline_slots) |*slot| {
        if (slot.stage != .idle) return false;
    }
    return true;
}

fn clients_settled(env: *const Env) bool {
    for (env.clients[0..env.swarm.clients_count]) |*client| {
        if (client.state == .waiting) return false;
    }
    return true;
}

fn stats_sample(env: *Env) void {
    const server = &env.server;
    var busy: u8 = 0;
    var first_trips: u8 = 0;
    var waits = server.mutation_waiting_head != null;
    for (server.pipeline_slots, 0..) |*slot, index| {
        if (slot.stage != .idle) busy += 1;
        if (!server.mutation_queue.holds(@intCast(index))) continue;
        if (slot.stage == .route_prefetch_pending) first_trips += 1;
        if (slot.stage == .execute_route_prefetch) waits = true;
    }
    if (busy == Server.pipeline_slots_max) env.stats.slots_full += 1;
    if (first_trips > 1) env.stats.first_trips_overlap += 1;
    if (waits) env.stats.turn_waits += 1;
}

/// `now_us` is a time the server read from the clock lately.
fn clock_showed(env: *const Env, now_us: i64) bool {
    for (env.clock[0..@min(env.ticks, clock_max)]) |reading| {
        if (reading == now_us) return true;
    }
    return false;
}

fn faults_maybe(env: *Env) void {
    if (env.prng.chance(env.swarm.clock_step)) {
        // Back as often as forward, by a second or by up to an hour.
        const seconds_max: u64 = if (env.prng.boolean()) 3 else 3_600;
        const seconds: i64 = @intCast(env.prng.range_inclusive(u64, 1, seconds_max));
        env.time_sim.advance(if (env.prng.boolean()) seconds else -seconds);
        env.stats.clock_steps += 1;
    }
    if (env.prng.chance(env.swarm.sidecar_restart)) {
        env.stats.sidecar_restarts += 1;
        sidecar_replace(env);
    }
    if (env.prng.chance(env.swarm.client_leaves)) {
        const index = env.prng.int_inclusive(u8, env.swarm.clients_count - 1);
        if (env.clients[index].state == .waiting) client_leave(env, index);
    }
    if (env.swarm.watchers_count > 0 and env.prng.chance(env.swarm.client_leaves)) {
        const index = env.prng.int_inclusive(u8, env.swarm.watchers_count - 1);
        if (env.watchers[index].state == .open) watcher_leave(env, index);
    }
}

// =====================================================================
// The commit order against the model.
// =====================================================================

/// The entries the server appended since the last step, in order: each
/// one a commit.
fn commits_take(env: *Env) void {
    for (0..history_max) |_| {
        const entry = env.commit_log.next() orelse return;
        commit_apply(env, entry);
    }
    @panic("mutation turn fuzz: more commits in one step than the model keeps");
}

fn commit_apply(env: *Env, entry: []const u8) void {
    const header = std.mem.bytesToValue(EntryHeader, entry[0..@sizeOf(EntryHeader)]);
    assert(header.entry_len == entry.len);
    // Nothing this fuzzer answers dispatches a worker: every entry is
    // a request's commit. Workers' dispatches, runs and the entries that
    // resolve them are `worker_lifecycle_fuzz.zig`'s.
    assert(header.entry_flags == .normal);
    assert(header.dispatch_count == 0);
    assert(header.completes_op == 0);
    const writes = entry[@sizeOf(EntryHeader)..];
    const operation: App.Operation = @enumFromInt(header.operation);
    const last_us = env.mutation_last_us;
    switch (operation) {
        .transfer_inventory, .create_order => {
            assert(header.write_count == 2);
            commit_transfer(env, operation, writes);
            // Its CALLs' time, which the entry holds in seconds.
            const now_us = request_get(env, write_tag(writes, 4)).?.now_us.?;
            assert(header.timestamp == @divFloor(now_us, std.time.us_per_s));
            if (now_us <= last_us) std.debug.panic("mutation turn fuzz: commit {d} is of the " ++
                "time {d}, and the one before it of {d}", .{ env.model.commits, now_us, last_us });
            env.mutation_last_us = now_us;
            if (now_us > env.sm.now_us) env.stats.commits_ahead += 1;
        },
        .cancel_order => {
            assert(header.write_count == 1);
            commit_native(env, writes);
            const second_us = header.timestamp * std.time.us_per_s;
            if (second_us + std.time.us_per_s <= last_us + 1) {
                std.debug.panic("mutation turn fuzz: commit {d}, a native one, is of the " ++
                    "second {d}, and the one before it of {d} us", .{
                    env.model.commits,
                    header.timestamp,
                    last_us,
                });
            }
            env.mutation_last_us = @max(second_us, last_us + 1);
        },
        else => std.debug.panic(
            "mutation turn fuzz: a commit of {s}, which no request of the fuzzer's makes",
            .{@tagName(operation)},
        ),
    }
}

/// A transfer committed: the model runs it on its own rows, and the
/// log's writes must be what that gives.
fn commit_transfer(env: *Env, operation: App.Operation, writes: []const u8) void {
    const tag = write_tag(writes, 4);
    const request = request_committing(env, tag);
    assert(request.kind.transfer());
    if (operation == .transfer_inventory) {
        assert(request.kind == .transfer_one_trip);
        assert(!request.rerouted);
    } else {
        assert(request.kind == .transfer_two_trips or request.rerouted);
    }

    const transfer = request.transfer;
    var accounts = env.model.current().*;
    const source = accounts[transfer.source];
    const target = accounts[transfer.target];
    const result = transfer_run(tag, transfer, source, target);
    const applied = switch (result) {
        .insufficient => commit_stale_panic(env, request, writes, "the serial order refuses it"),
        .applied => |applied| applied,
    };
    var encoder: Encoder = .{ .buffer = env.expected };
    transfer_writes_encode(&encoder, transfer, applied.source, applied.target);
    if (!std.mem.eql(u8, encoder.written(), writes)) {
        commit_stale_panic(env, request, writes, "its writes are not the serial order's");
    }
    accounts[transfer.source] = applied.source;
    accounts[transfer.target] = applied.target;
    env.model.commit_append(&accounts);
    request.commit = env.model.commits;
    env.stats.commits_transfer += 1;
}

fn commit_native(env: *Env, writes: []const u8) void {
    const tag = write_tag(writes, 3);
    const request = request_committing(env, tag);
    assert(request.kind == .native);

    var accounts = env.model.current().*;
    const after = native_run(tag, accounts[request.account]);
    var encoder: Encoder = .{ .buffer = env.expected };
    native_write_encode(&encoder, request.account, after);
    if (!std.mem.eql(u8, encoder.written(), writes)) {
        commit_stale_panic(env, request, writes, "its write is not the serial order's");
    }
    accounts[request.account] = after;
    env.model.commit_append(&accounts);
    request.commit = env.model.commits;
    env.stats.commits_native += 1;
}

/// The request a committed write names: sent by this fuzzer, not yet
/// committed (exactly once), and not one its client was told changed
/// nothing.
fn request_committing(env: *Env, tag: u64) *Request {
    const request = request_get(env, tag) orelse std.debug.panic(
        "mutation turn fuzz: the log commits request {d}, which is not in flight",
        .{tag},
    );
    if (request.commit) |commit| std.debug.panic(
        "mutation turn fuzz: request {d} is in the log twice (commit {d}, and commit {d})",
        .{ tag, commit, env.model.commits + 1 },
    );
    switch (request.state) {
        .in_flight, .abandoned => {},
        .answered_unchanged, .answered_nothing => std.debug.panic(
            "mutation turn fuzz: request {d} committed after its client was told nothing " ++
                "changed ({s})",
            .{ tag, @tagName(request.state) },
        ),
        .answered_applied => unreachable, // Told applied only once committed.
    }
    return request;
}

/// The tag the last parameter of a log entry's first write names: the
/// request whose write it is.
fn write_tag(writes: []const u8, param_count: u8) u64 {
    const sql_len = std.mem.readInt(u16, writes[0..2], .big);
    var pos: usize = 2 + sql_len;
    assert(writes[pos] == param_count);
    pos += 1;
    var value: protocol.Value = undefined;
    for (0..param_count) |_| {
        const read = protocol.read_value(writes, pos).?;
        value = read.value;
        pos = read.pos;
    }
    const tag = stdx.parse_uuid(value.text).?;
    assert(tag != 0);
    assert(tag <= std.math.maxInt(u64));
    return @intCast(tag);
}

/// A commit the serial order does not give: what the request wrote of
/// its first account, and what the model holds of it.
fn commit_stale_panic(
    env: *Env,
    request: *const Request,
    writes: []const u8,
    why: []const u8,
) noreturn {
    const index = if (request.kind == .native) request.account else request.transfer.source;
    const model = env.model.current()[index];
    // The first write's integers (a transfer's inventory and version, a
    // native's version), after its id and before its tag.
    var pos: usize = 2 + @as(usize, std.mem.readInt(u16, writes[0..2], .big)) + 1;
    pos = protocol.read_value(writes, pos).?.pos;
    var written: [2]i64 = .{ -1, -1 };
    for (&written) |*value| {
        const read = protocol.read_value(writes, pos).?;
        if (read.value != .integer) break;
        value.* = read.value.integer;
        pos = read.pos;
    }
    std.debug.panic("mutation turn fuzz: commit {d}, request {d} ({s}, account {d}): {s}. " ++
        "The log wrote {d} then {d}; the model holds inventory {d}, version {d}, last " ++
        "written by request {d}: it read rows another commit has since changed", .{
        env.model.commits + 1, request.tag,  @tagName(request.kind), index,
        why,                   written[0],   written[1],             model.inventory,
        model.version,         model.writer,
    });
}

/// The database holds the model's accounts, every one, and the
/// inventory it started with.
fn database_check(env: *Env) void {
    const Row = struct { id: [32]u8, inventory: i64, version: i64, description: [32]u8 };
    const rows = env.storage.query_all(
        Row,
        accounts_max,
        "SELECT id, inventory, version, description FROM products ORDER BY id LIMIT 8;",
        .{},
    ).?;
    assert(rows.len == env.model.accounts_count);
    const accounts = env.model.current();
    var total: i64 = 0;
    for (rows.slice(), 0..) |*row, index| {
        assert(account_index(stdx.parse_uuid(&row.id).?) == index);
        total += row.inventory;
        const account = accounts[index];
        const writer = writer_parse(std.mem.sliceTo(&row.description, 0));
        if (row.inventory != account.inventory or row.version != account.version or
            writer != account.writer)
        {
            std.debug.panic("mutation turn fuzz: after commit {d}, account {d} holds " ++
                "{d}.{d}.{x} and the model {d}.{d}.{x}", .{
                env.model.commits, index,             row.inventory,   row.version,
                writer,            account.inventory, account.version, account.writer,
            });
        }
    }
    assert(total == env.model.inventory_total);
}

fn writer_parse(text: []const u8) u64 {
    if (text.len == 0) return 0;
    const writer = stdx.parse_uuid(text).?;
    assert(writer != 0);
    assert(writer <= std.math.maxInt(u64));
    return @intCast(writer);
}

// =====================================================================
// The clients.
// =====================================================================

fn request_get(env: *Env, tag: u64) ?*Request {
    assert(tag != 0);
    const request = &env.requests[tag % requests_max];
    if (request.tag != tag) return null;
    return request;
}

fn clients_send(env: *Env) void {
    for (env.clients[0..env.swarm.clients_count], 0..) |*client, index| {
        if (client.state != .idle) continue;
        if (!env.prng.chance(env.swarm.send)) continue;
        request_send(env, @intCast(index));
    }
}

fn request_send(env: *Env, client_index: u8) void {
    const client = &env.clients[client_index];
    assert(client.state == .idle);
    const tag = env.tag_next;
    env.tag_next += 1;
    const request = &env.requests[tag % requests_max];
    // The request this one takes the place of is done with: answered,
    // or abandoned longer ago than it could still commit.
    if (request.tag != 0) {
        assert(request.state != .in_flight);
        if (request.state == .abandoned) {
            assert(env.ticks - request.abandoned_tick > request_ticks_max);
        }
    }
    const accounts_count = env.swarm.accounts_count;
    const source = env.prng.int_inclusive(u8, accounts_count - 1);
    const target_offset = env.prng.range_inclusive(u8, 1, accounts_count - 1);
    request.* = .{
        .tag = tag,
        .kind = env.prng.enum_weighted(RequestKind, env.swarm.request),
        .transfer = .{
            .source = source,
            .target = (source + target_offset) % accounts_count,
            .quantity = env.prng.range_inclusive(u32, 1, env.swarm.quantity_max),
        },
        .account = source,
        .commits_sent = env.model.commits,
    };
    request_inject(env, client_index + 1, request);
    client.* = .{ .state = .waiting, .tag = tag, .sent_tick = env.ticks };
    env.stats.requests += 1;
}

fn request_inject(env: *Env, connection: usize, request: *const Request) void {
    // SimIO keeps what a connection sent in one buffer, which a
    // keep-alive connection would fill. The server read the last request
    // whole before it answered it: the buffer starts again.
    const io_client = &env.io.clients[connection];
    assert(io_client.accepted);
    assert(io_client.send_pos == io_client.send_len);
    io_client.send_len = 0;
    io_client.send_pos = 0;

    var path_buffer: [128]u8 = undefined;
    var body_buffer: [Request.body_len]u8 = undefined;
    var source_hex: [32]u8 = undefined;
    var target_hex: [32]u8 = undefined;
    stdx.write_uuid_to_buf(&source_hex, account_id(request.transfer.source));
    stdx.write_uuid_to_buf(&target_hex, account_id(request.transfer.target));
    switch (request.kind) {
        .transfer_one_trip => env.io.inject_post(connection, std.fmt.bufPrint(
            &path_buffer,
            "/products/{s}/transfer-inventory/{s}",
            .{ &source_hex, &target_hex },
        ) catch unreachable, request.body(&body_buffer)),
        .transfer_two_trips, .read_all_shared_path => {
            env.io.inject_post(connection, "/orders", request.body(&body_buffer));
        },
        .read_one => env.io.inject_get(connection, std.fmt.bufPrint(
            &path_buffer,
            "/products/{s}/inventory",
            .{&source_hex},
        ) catch unreachable),
        .read_all_one_trip => env.io.inject_get(connection, "/"),
        .read_all_two_trips => env.io.inject_get(connection, accounts_path),
        .native => {
            var id_hex: [32]u8 = undefined;
            stdx.write_uuid_to_buf(&id_hex, account_id(request.account) | request.tag);
            env.io.inject_post(connection, std.fmt.bufPrint(
                &path_buffer,
                "/orders/{s}/cancel",
                .{&id_hex},
            ) catch unreachable, "");
        },
    }
}

/// A client with a request in flight goes away; a new connection takes
/// its place. Its request may commit or not.
fn client_leave(env: *Env, client_index: u8) void {
    const client = &env.clients[client_index];
    assert(client.state == .waiting);
    const request = request_get(env, client.tag).?;
    assert(request.state == .in_flight);
    request.state = .abandoned;
    request.abandoned_tick = env.ticks;
    env.stats.abandoned += 1;
    env.stats.done += 1;
    env.io.disconnect_client(client_index + 1);
    env.io.connect_client(client_index + 1, http_listen_fd);
    client.state = .connecting;
}

fn clients_poll(env: *Env) void {
    for (env.clients[0..env.swarm.clients_count], 0..) |*client, index| {
        const connection = index + 1;
        switch (client.state) {
            .connecting => if (env.io.clients[connection].accepted) {
                client.state = .idle;
            },
            .idle => {},
            .waiting => {
                const response = response_complete(env, connection) orelse {
                    if (env.ticks - client.sent_tick > request_ticks_max) {
                        const request = request_get(env, client.tag).?;
                        std.debug.panic(
                            "mutation turn fuzz: request {d} ({s}) took over {d} ticks",
                            .{ request.tag, @tagName(request.kind), request_ticks_max },
                        );
                    }
                    continue;
                };
                response_check(env, request_get(env, client.tag).?, response);
                env.stats.done += 1;
                const io_client = &env.io.clients[connection];
                io_client.recv_len = 0;
                if (io_client.server_closed) {
                    env.io.connect_client(connection, http_listen_fd);
                    client.state = .connecting;
                } else {
                    client.state = .idle;
                }
            },
        }
    }
}

/// The response, once the client has all of it and the server is done
/// with the connection: closed, or waiting for the next request.
fn response_complete(env: *Env, connection: usize) ?SimIO.HttpResponse {
    const client = &env.io.clients[connection];
    if (client.server_closed) return env.io.read_close_response(connection);
    const response = env.io.read_response(connection) orelse return null;
    for (env.server.connections) |*server_connection| {
        if (server_connection.fd == client.fd) {
            return if (server_connection.state == .receiving) response else null;
        }
    }
    return null;
}

// =====================================================================
// The watchers: streams of one account's page.
// =====================================================================

fn watchers_poll(env: *Env) void {
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        const io_client = &env.io.clients[watcher_client_first + index];
        switch (watcher.state) {
            .connecting => if (io_client.accepted) watcher_ask(env, @intCast(index)),
            .opening => watcher_open_read(env, @intCast(index)),
            .open => watcher_events_take(env, @intCast(index)),
        }
    }
}

/// The watcher's stream request, on its account's page, with its own visitor.
fn watcher_ask(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .connecting);
    var id_hex: [32]u8 = undefined;
    stdx.write_uuid_to_buf(&id_hex, account_id(watcher.account));
    var path_buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/products/{s}/inventory", .{&id_hex}) catch
        unreachable;
    const cookie = env.io.cookie;
    env.io.cookie = .{ .signed = .{
        .visitor = watcher_visitor(index),
        .user = 0,
        .issued_ms = sim_io.cookie_issued_ms,
    } };
    env.io.inject_get_stream(watcher_client_first + index, path, App.engine_build);
    env.io.cookie = cookie;
    watcher.state = .opening;
    watcher.floor = env.model.commits;
    watcher.events = 0;
    watcher.page_len = 0;
    watcher.ended_whole = false;
}

/// The answer to the watcher's GET: a stream's headers and its first
/// event, or, when its first page was not given (its first render
/// failed, or its stream was ended first), the headers, one `retry`
/// chunk, the terminating chunk and the connection's end. Never the
/// failure page.
fn watcher_open_read(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .opening);
    const client = watcher_client_first + index;
    const io_client = &env.io.clients[client];
    const data = io_client.recv_buf[0..io_client.recv_len];
    const header_end = (std.mem.indexOf(u8, data, "\r\n\r\n") orelse {
        if (io_client.server_closed) std.debug.panic(
            "mutation turn fuzz: watcher {d}'s connection ended with no answer",
            .{index},
        );
        return;
    }) + 4;
    if (!std.mem.startsWith(u8, data, sse.stream_status_and_headers)) {
        if (!io_client.server_closed) return;
        const response = env.io.read_close_response(client).?;
        if (response.failure()) |outcome| std.debug.panic(
            "mutation turn fuzz: watcher {d} was given the failure page ({s})",
            .{ index, @tagName(outcome) },
        );
        std.debug.panic(
            "mutation turn fuzz: watcher {d} was answered a page, not a stream",
            .{index},
        );
    }
    // A cookie that verifies names no new visitor: no Set-Cookie.
    assert(header_end == sse.stream_status_and_headers.len + 2);
    // Its first chunk says which: a page, or the retry.
    const rest = data[header_end..];
    const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse return;
    const size = std.fmt.parseInt(u32, rest[0..line_end], 16) catch unreachable;
    assert(size > 0);
    if (rest.len < line_end + 2 + size + 2) return;
    if (std.mem.startsWith(u8, rest[line_end + 2 ..], "retry: ")) {
        // The connection ends after it: nothing more is sent.
        if (!io_client.server_closed) return;
        assert(std.mem.eql(u8, rest[line_end + 2 + size + 2 ..], sse.stream_end_chunk));
        env.stats.streams_retried += 1;
        watcher_reconnect(env, index);
        return;
    }
    watcher_consume(env, index, header_end);
    watcher.state = .open;
    env.stats.streams_opened += 1;
    return watcher_events_take(env, index);
}

/// The stream's whole chunks, each one event, checked and taken from
/// the client's buffer. A stream the server ended is asked for again.
fn watcher_events_take(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .open);
    const io_client = &env.io.clients[watcher_client_first + index];
    while (true) {
        const data = io_client.recv_buf[0..io_client.recv_len];
        const line_end = std.mem.indexOf(u8, data, "\r\n") orelse break;
        const size = std.fmt.parseInt(u32, data[0..line_end], 16) catch unreachable;
        const chunk_end = line_end + 2 + size + 2;
        if (data.len < chunk_end) break;
        assert(std.mem.eql(u8, data[chunk_end - 2 .. chunk_end], "\r\n"));
        if (size == 0) {
            // The terminating chunk: the server ended the stream, and
            // closes it next.
            assert(data.len == chunk_end);
            watcher_consume(env, index, chunk_end);
            assert(!watcher.ended_whole);
            watcher.ended_whole = true;
            break;
        }
        watcher_event_check(env, index, data[line_end + 2 ..][0..size]);
        watcher_consume(env, index, chunk_end);
    }
    if (!io_client.server_closed) return;
    // Ended whole: a watcher reads all along, so none is cut.
    assert(io_client.recv_len == 0);
    assert(watcher.ended_whole);
    env.stats.streams_ended += 1;
    watcher_reconnect(env, index);
}

/// An event: a heartbeat, or the page of a state the model had, of the
/// watcher's account and for its visitor, no older than the last one.
fn watcher_event_check(env: *Env, index: u8, event: []const u8) void {
    const watcher = &env.watchers[index];
    // No refusal: at most `watchers_max` visitors, each with a stream.
    assert(!std.mem.startsWith(u8, event, "retry: "));
    if (std.mem.eql(u8, event, ":\n\n")) return;
    // The reads of a render in flight are at most a CALL's timeout old,
    // in which fewer commits happen than the model keeps.
    const oldest = env.model.commits -| (history_max - 1);
    const floor = @max(watcher.floor, oldest);
    var page_buffer: [page_max]u8 = undefined;
    var event_buffer: [2 * page_max]u8 = undefined;
    for (floor..env.model.commits + 1) |commit| {
        const page = watcher_page(env, index, commit, &page_buffer);
        const expected = sim_io.page_event(&event_buffer, App.engine_build, page);
        if (!std.mem.eql(u8, expected, event)) continue;
        // A page equal to the last one sent is not sent again.
        if (watcher.events > 0 and std.mem.eql(u8, page, watcher.page[0..watcher.page_len])) {
            std.debug.panic("mutation turn fuzz: watcher {d} was sent '{s}' twice in a row", .{
                index,
                page,
            });
        }
        watcher.floor = commit;
        watcher.events += 1;
        stdx.copy_disjoint(.exact, u8, watcher.page[0..page.len], page);
        watcher.page_len = @intCast(page.len);
        env.stats.stream_events += 1;
        return;
    }
    std.debug.panic("mutation turn fuzz: watcher {d} (visitor {x}, account {d}) was sent " ++
        "'{s}', which no state of commit {d} to {d} gives it", .{
        index,         watcher_visitor(index), watcher.account, event,
        watcher.floor, env.model.commits,
    });
}

/// The page a render of `commit`'s state gives the watcher.
fn watcher_page(env: *const Env, index: u8, commit: u64, buffer: *[page_max]u8) []const u8 {
    const account = env.watchers[index].account;
    const rows = [1]AccountRow{.{ .index = account, .account = env.model.state(commit)[account] }};
    return read_page(buffer, watcher_visitor(index), &rows);
}

fn watcher_consume(env: *Env, index: u8, len: usize) void {
    const io_client = &env.io.clients[watcher_client_first + index];
    assert(len <= io_client.recv_len);
    const remaining: u32 = io_client.recv_len - @as(u32, @intCast(len));
    stdx.copy_left(
        .exact,
        u8,
        io_client.recv_buf[0..remaining],
        io_client.recv_buf[len..io_client.recv_len],
    );
    io_client.recv_len = remaining;
}

fn watcher_reconnect(env: *Env, index: u8) void {
    env.io.connect_client(watcher_client_first + index, http_listen_fd);
    env.watchers[index].state = .connecting;
}

/// The tab closes; another opens in its place.
fn watcher_leave(env: *Env, index: u8) void {
    assert(env.watchers[index].state == .open);
    env.stats.watcher_leaves += 1;
    env.io.disconnect_client(watcher_client_first + index);
    watcher_reconnect(env, index);
}

/// Nothing commits any more and no fault is made: once every stream
/// due has been rendered, each watcher's last event is the page of the
/// model's last state.
fn watchers_quiet_check(env: *Env) void {
    env.swarm.handle_fails = PRNG.Ratio.zero();
    env.swarm.call_silent = PRNG.Ratio.zero();
    env.swarm.sidecar_restart = PRNG.Ratio.zero();
    env.swarm.client_leaves = PRNG.Ratio.zero();
    const commits = env.model.commits;
    // The longest backoff, then a render of each stream in turn.
    const ticks = constants.live_backoff_max_ticks + 2 * request_ticks_max +
        watchers_max * constants.live_render_gap_ticks;
    for (0..ticks) |_| step(env, false);
    for (0..request_ticks_max) |_| {
        if (pipeline_idle(env) and watchers_open(env)) break;
        step(env, false);
    } else @panic("mutation turn fuzz: the streams did not settle");
    assert(env.model.commits == commits);
    var page_buffer: [page_max]u8 = undefined;
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        const page = watcher_page(env, @intCast(index), commits, &page_buffer);
        const shown = watcher.page[0..watcher.page_len];
        if (!std.mem.eql(u8, page, shown)) std.debug.panic(
            "mutation turn fuzz: watcher {d} last shown '{s}'; the last state gives '{s}'",
            .{ index, shown, page },
        );
    }
}

fn watchers_open(env: *const Env) bool {
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        if (watcher.state != .open or watcher.events == 0) return false;
        if (env.io.clients[watcher_client_first + index].recv_len > 0) return false;
    }
    return true;
}

// =====================================================================
// A response against the commit order and the model.
// =====================================================================

fn response_check(env: *Env, request: *Request, response: SimIO.HttpResponse) void {
    assert(request.state == .in_flight);
    assert(response.status_code == 200);
    if (response.failure()) |outcome| {
        switch (outcome) {
            .nothing_applied, .failed => {
                if (request.commit) |commit| std.debug.panic(
                    "mutation turn fuzz: request {d} was told nothing changed ({s}), and the " ++
                        "log has it as commit {d}",
                    .{ request.tag, @tagName(outcome), commit },
                );
                request.state = .answered_nothing;
                if (outcome == .failed) env.stats.failed += 1 else env.stats.nothing_applied += 1;
            },
            .saved_not_shown => {
                assert(request.kind.mutation());
                assert(request.commit != null);
                request.state = .answered_applied;
                env.stats.saved_not_shown += 1;
            },
        }
        return;
    }
    switch (request.kind) {
        .transfer_one_trip, .transfer_two_trips => {
            transfer_response_check(env, request, response.body);
        },
        .native => native_response_check(env, request, response.body),
        .read_one,
        .read_all_one_trip,
        .read_all_two_trips,
        .read_all_shared_path,
        => {
            read_response_check(env, request, response.body);
            request.state = .answered_unchanged;
            env.stats.reads += 1;
        },
    }
}

/// Applied: the page shows the rows the model had just before its
/// commit. Refused: the page shows a state the model had while the
/// request was in flight, one that refuses it.
fn transfer_response_check(env: *Env, request: *Request, body: []const u8) void {
    const transfer = request.transfer;
    var page_buffer: [page_max]u8 = undefined;
    if (request.commit) |commit| {
        const before = env.model.state(commit - 1);
        const source = before[transfer.source];
        const target = before[transfer.target];
        const result = transfer_run(request.tag, transfer, source, target);
        const page = transfer_page(&page_buffer, request.tag, source, target, result);
        if (!std.mem.eql(u8, page, body)) std.debug.panic(
            "mutation turn fuzz: request {d}, commit {d}, was shown '{s}'; serially it is '{s}'",
            .{ request.tag, commit, body, page },
        );
        request.state = .answered_applied;
        return;
    }
    for (request.commits_sent..env.model.commits + 1) |commit| {
        const state = env.model.state(commit);
        const source = state[transfer.source];
        const target = state[transfer.target];
        const result = transfer_run(request.tag, transfer, source, target);
        if (result != .insufficient) continue;
        const page = transfer_page(&page_buffer, request.tag, source, target, result);
        if (std.mem.eql(u8, page, body)) {
            request.state = .answered_unchanged;
            env.stats.refusals += 1;
            return;
        }
    }
    std.debug.panic("mutation turn fuzz: request {d} was shown '{s}', which no state from " ++
        "commit {d} to {d} gives, and the log does not have it", .{
        request.tag, body, request.commits_sent, env.model.commits,
    });
}

fn native_response_check(env: *Env, request: *Request, body: []const u8) void {
    const commit = request.commit orelse std.debug.panic(
        "mutation turn fuzz: native request {d} was shown '{s}', and the log does not have it",
        .{ request.tag, body },
    );
    const before = env.model.state(commit - 1)[request.account];
    var page_buffer: [page_max]u8 = undefined;
    const page = native_page(&page_buffer, request.tag, before.version);
    if (!std.mem.eql(u8, page, body)) std.debug.panic(
        "mutation turn fuzz: native request {d}, commit {d}, was shown '{s}'; serially '{s}'",
        .{ request.tag, commit, body, page },
    );
    request.state = .answered_applied;
}

/// A read shows a state the model had while it was in flight: what was
/// committed between its sending and its answer, all of it or none.
fn read_response_check(env: *Env, request: *Request, body: []const u8) void {
    assert(request.commit == null);
    var page_buffer: [page_max]u8 = undefined;
    for (request.commits_sent..env.model.commits + 1) |commit| {
        var rows_buffer: [accounts_max]AccountRow = undefined;
        const rows = read_rows_of(env, request, env.model.state(commit), &rows_buffer);
        if (std.mem.eql(u8, read_page(&page_buffer, request_visitor, rows), body)) return;
    }
    std.debug.panic("mutation turn fuzz: read {d} ({s}) was shown '{s}', which no state " ++
        "from commit {d} to {d} gives", .{
        request.tag, @tagName(request.kind), body, request.commits_sent, env.model.commits,
    });
}

fn read_rows_of(
    env: *const Env,
    request: *const Request,
    accounts: *const Accounts,
    rows: *[accounts_max]AccountRow,
) []const AccountRow {
    if (request.kind == .read_one) {
        rows[0] = .{ .index = request.account, .account = accounts[request.account] };
        return rows[0..1];
    }
    assert(!request.kind.mutation());
    for (0..env.model.accounts_count) |index| {
        rows[index] = .{ .index = @intCast(index), .account = accounts[index] };
    }
    return rows[0..env.model.accounts_count];
}

// =====================================================================
// The simulated sidecar: CALLs in, RESULTs out.
// =====================================================================

fn bus_connections_closed(env: *Env) bool {
    for (&env.server.sidecar_bus.connections) |*connection| {
        if (connection.state != .closed) return false;
    }
    return true;
}

/// A sidecar process connects and says READY. A new process each time:
/// it has seen no CALL.
fn sidecar_connect(env: *Env) void {
    assert(!env.server.sidecar_any_ready());
    env.process += 0x1_0000;
    env.holders = @splat(.{});
    env.pending = @splat(null);
    env.io.connect_client(sidecar_client, sidecar_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[sidecar_client].accepted) break;
    } else @panic("mutation turn fuzz: the sidecar's connection was not accepted");
    // Started now, in the one place there is; the one before reaped.
    if (env.server.supervised.places[0] != null) {
        Server.Processes.supervised_reaped(&env.server, 0);
    }
    Server.Processes.supervised_started(&env.server, 0, .{
        .id = env.process,
        .role = .requests,
        .group = env.io.client_peer_group(sidecar_client),
    });

    var ready: [protocol.ready_frame_size]u8 = undefined;
    protocol.build_ready_frame(
        &ready,
        registry_checksum,
        env.process,
        0,
        App.build_digest,
        .requests,
    );
    var wire: [8 + protocol.ready_frame_size]u8 = undefined;
    env.io.inject_bytes(sidecar_client, sim_io.build_wire_frame(&wire, &ready));
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.server.sidecar_any_ready()) return;
    }
    @panic("mutation turn fuzz: READY was not taken");
}

/// The server closed the sidecar's connection (it waited out a CALL
/// never answered): the process is gone, and another starts.
fn sidecar_ensure(env: *Env) void {
    if (env.server.sidecar_any_ready()) return;
    sidecar_replace(env);
}

/// The sidecar process ends, with whatever it had not answered, and
/// another starts. The server answers what was in flight to it.
fn sidecar_replace(env: *Env) void {
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    env.pending = @splat(null);
    for (0..request_ticks_max) |_| {
        if (bus_connections_closed(env)) break;
        tick(env);
    } else @panic("mutation turn fuzz: the sidecar's connection did not close");
    sidecar_connect(env);
}

/// The CALLs the server sent since the last step, each to be answered
/// after its delay, or never.
fn calls_take(env: *Env) void {
    if (!env.server.sidecar_any_ready()) return;
    const region = env.server.shm_bus.region orelse return;
    for (&region.slots, &env.holders, &env.pending) |*slot, *holder, *pending| {
        // A process runs only the CALLs given to it; one given up before
        // it ran is finished with nothing as it is taken (rule H).
        const taken = shm_process.call_take(slot, holder, env.process, &env.call_buf);
        const assignment = switch (taken) {
            .call => |call| call.assignment,
            .none, .other => continue,
            .finished => |why| {
                assert(why == .cancelled);
                continue;
            },
        };
        // Pair: a slot is given again only after its last `done`.
        assert(pending.* == null);
        const silent = env.prng.chance(env.swarm.call_silent);
        if (silent) env.stats.calls_silent += 1;
        pending.* = .{
            .assignment = assignment,
            .due_tick = env.ticks + env.prng.int_inclusive(u32, env.swarm.delay_ticks_max),
            .silent = silent,
        };
    }
}

/// The CALLs due, answered in a random order.
fn calls_answer(env: *Env) void {
    var due: [Server.pipeline_slots_max]u8 = undefined;
    var due_count: u8 = 0;
    for (&env.pending, 0..) |*pending, index| {
        const call = pending.* orelse continue;
        if (call.silent) continue;
        if (call.due_tick > env.ticks) continue;
        due[due_count] = @intCast(index);
        due_count += 1;
    }
    env.prng.shuffle(u8, due[0..due_count]);
    for (due[0..due_count]) |index| {
        const call = env.pending[index].?;
        env.pending[index] = null;
        call_answer(env, index, call.assignment);
    }
}

const Call = struct {
    slot: u8,
    assignment: u64,
    request_id: u64,
    function: Function,
    /// The visitor and the time the operation's context names.
    visitor: u128,
    now_us: i64,
    args: []const u8,

    const Function = enum { handle_render, route_prefetch, submitted_prefetch };
};

fn call_answer(env: *Env, slot_index: u8, assignment: u64) void {
    if (!env.server.sidecar_any_ready()) return;
    const slot = &env.server.shm_bus.region.?.slots[slot_index];
    // Given up since: finished with nothing, the slot the server's.
    const taken = shm_process.call_again(slot, assignment, env.process, &env.call_buf) orelse
        return;
    // [context][args]
    const context = protocol.operation_context_read(taken.args).?;
    const call: Call = .{
        .slot = slot_index,
        .assignment = assignment,
        .request_id = taken.request_id,
        .function = std.meta.stringToEnum(Call.Function, taken.name).?,
        .visitor = context.visitor,
        .now_us = context.now_us,
        .args = taken.args[protocol.operation_context_size..],
    };
    switch (call.function) {
        .handle_render => handle_render_answer(env, call),
        .route_prefetch => route_prefetch_answer(env, call),
        // Nothing this fuzzer answers dispatches a worker: no
        // operation is ever submitted (`worker_lifecycle_fuzz.zig`
        // submits them).
        .submitted_prefetch => unreachable,
    }
}

/// handle_render args after the operation's context:
///   [operation u16][id 16][route_len u16][route][params_len u16]
///   [params][body_len u16][body][row_set_count u8][row sets]
const HandleRender = struct {
    operation: App.Operation,
    routed: bool,
    body: []const u8,
    row_set_count: u8,
    rows: []const u8,

    fn parse(args: []const u8) HandleRender {
        const route_len = std.mem.readInt(u16, args[18..20], .big);
        const params_at = 20 + @as(usize, route_len);
        const params_len = std.mem.readInt(u16, args[params_at..][0..2], .big);
        const body_at = params_at + 2 + params_len;
        const body_len = std.mem.readInt(u16, args[body_at..][0..2], .big);
        const count_at = body_at + 2 + body_len;
        return .{
            .operation = @enumFromInt(std.mem.readInt(u16, args[0..2], .big)),
            .routed = route_len > 0,
            .body = args[body_at + 2 ..][0..body_len],
            .row_set_count = args[count_at],
            .rows = args[count_at + 1 ..],
        };
    }
};

fn handle_render_answer(env: *Env, call: Call) void {
    const seen = HandleRender.parse(call.args);
    if (App.is_cron(seen.operation)) return cron_answer(env, call, seen);
    switch (seen.operation) {
        .transfer_inventory, .create_order => transfer_answer(env, call, seen),
        .get_product_inventory,
        .page_load_dashboard,
        .list_products,
        => read_answer(env, call, seen),
        else => std.debug.panic(
            "mutation turn fuzz: a handle_render CALL of {s}, which no request makes",
            .{@tagName(seen.operation)},
        ),
    }
}

/// Every CALL of a request carries the time its first did.
fn request_time_check(request: *Request, call: Call) void {
    assert(call.now_us > 0);
    if (request.now_us) |now_us| assert(call.now_us == now_us);
    request.now_us = call.now_us;
}

/// A transfer's handle, from the rows its CALL carried.
fn transfer_answer(env: *Env, call: Call, seen: HandleRender) void {
    const request = request_of_body(env, seen.body);
    assert(request.kind.transfer());
    request_time_check(request, call);
    if (seen.routed) {
        assert(seen.operation == .transfer_inventory);
        assert(request.kind == .transfer_one_trip);
        assert(!request.rerouted);
        if (env.prng.chance(env.swarm.reroute)) {
            request.rerouted = true;
            env.stats.reroutes += 1;
            var encoder: Encoder = .{ .buffer = env.answer };
            route_transfer_encode(&encoder, request);
            return result_write(env, call, .rerouted, encoder.written());
        }
    } else {
        assert(seen.operation == .create_order);
        assert(request.kind == .transfer_two_trips or request.rerouted);
    }
    if (env.prng.chance(env.swarm.handle_fails)) {
        env.stats.handle_failures += 1;
        return result_write(env, call, .failure, "the handler threw");
    }

    assert(seen.row_set_count == 2);
    var source: [1]AccountRow = undefined;
    var target: [1]AccountRow = undefined;
    var pos: usize = 0;
    pos = rows_read(seen.rows, pos, &source, 1);
    pos = rows_read(seen.rows, pos, &target, 1);
    assert(pos == seen.rows.len);
    // The rows the server read are the request's.
    assert(source[0].index == request.transfer.source);
    assert(target[0].index == request.transfer.target);

    const source_read = source[0].account;
    const target_read = target[0].account;
    const result = transfer_run(request.tag, request.transfer, source_read, target_read);
    const fails = result == .applied and env.prng.chance(env.swarm.write_fails);
    if (fails) env.stats.write_failures += 1;
    var page_buffer: [page_max]u8 = undefined;
    const page = transfer_page(&page_buffer, request.tag, source_read, target_read, result);
    var encoder: Encoder = .{ .buffer = env.answer };
    switch (result) {
        .insufficient => answer_head_encode(&encoder, "insufficient_inventory", 0),
        .applied => |applied| {
            answer_head_encode(&encoder, "ok", if (fails) 3 else 2);
            transfer_writes_encode(&encoder, request.transfer, applied.source, applied.target);
            if (fails) taken_write_encode(&encoder);
        },
    }
    answer_tail_encode(&encoder, page);
    result_write(env, call, .success, encoder.written());
}

/// A read's handle and render, from the rows its CALL carried: one
/// account, or every account (on one trip, the dashboard's, which may
/// be rerouted to two; or on two, `list_products`').
fn read_answer(env: *Env, call: Call, seen: HandleRender) void {
    switch (seen.operation) {
        .get_product_inventory, .page_load_dashboard => assert(seen.routed),
        .list_products => assert(!seen.routed),
        else => unreachable,
    }
    if (seen.operation == .list_products and seen.body.len > 0) {
        // Its path was a mutation's: the time it was given as one.
        const request = request_of_body(env, seen.body);
        assert(request.kind == .read_all_shared_path);
        request_time_check(request, call);
    } else {
        assert(clock_showed(env, call.now_us));
    }
    if (seen.operation == .page_load_dashboard) {
        if (env.prng.chance(env.swarm.reroute)) {
            env.stats.reroutes += 1;
            var encoder: Encoder = .{ .buffer = env.answer };
            route_read_encode(&encoder, "");
            return result_write(env, call, .rerouted, encoder.written());
        }
    }
    if (env.prng.chance(env.swarm.handle_fails)) {
        env.stats.handle_failures += 1;
        return result_write(env, call, .failure, "the handler threw");
    }
    var rows: [accounts_max]AccountRow = undefined;
    const count: u8 = if (seen.operation == .get_product_inventory) 1 else env.model.accounts_count;
    var pos = rows_read(seen.rows, 0, &rows, count);
    if (seen.operation == .page_load_dashboard) {
        // Its products, then its collections and orders: the fuzzer
        // writes neither, so they hold no rows.
        assert(seen.row_set_count == 3);
        pos = rows_read(seen.rows, pos, rows[0..0], 0);
        pos = rows_read(seen.rows, pos, rows[0..0], 0);
    } else {
        assert(seen.row_set_count == 1);
    }
    assert(pos == seen.rows.len);
    var page_buffer: [page_max]u8 = undefined;
    var encoder: Encoder = .{ .buffer = env.answer };
    answer_head_encode(&encoder, "ok", 0);
    answer_tail_encode(&encoder, read_page(&page_buffer, call.visitor, rows[0..count]));
    result_write(env, call, .success, encoder.written());
}

/// A cron's run: nothing to do, nothing written.
fn cron_answer(env: *Env, call: Call, seen: HandleRender) void {
    assert(!seen.routed);
    assert(seen.body.len == 0);
    var encoder: Encoder = .{ .buffer = env.answer };
    answer_head_encode(&encoder, "ok", 0);
    answer_tail_encode(&encoder, null);
    result_write(env, call, .success, encoder.written());
}

/// route_prefetch args after the operation's context:
///   [method u8][path_len u16][path][body_len u16][body]
/// A two-trip transfer's (`POST /orders`), or a two-trip read of every
/// account's (`accounts_path`, or a transfer's path and body): none has
/// queries the server can run.
fn route_prefetch_answer(env: *Env, call: Call) void {
    const path_len = std.mem.readInt(u16, call.args[1..3], .big);
    const path = call.args[3..][0..path_len];
    const body_len = std.mem.readInt(u16, call.args[3 + path_len ..][0..2], .big);
    const body = call.args[3 + path_len + 2 ..][0..body_len];
    const read = std.mem.eql(u8, path, accounts_path);
    if (read) {
        assert(body_len == 0);
        assert(clock_showed(env, call.now_us));
    } else {
        // Its time was taken before this, the first of its CALLs.
        request_time_check(request_of_body(env, body), call);
        assert(std.mem.eql(u8, path, "/orders"));
    }
    if (env.prng.chance(env.swarm.handle_fails)) {
        env.stats.handle_failures += 1;
        return result_write(env, call, .failure, "route threw");
    }
    var encoder: Encoder = .{ .buffer = env.answer };
    if (read) {
        route_read_encode(&encoder, "");
    } else {
        const request = request_of_body(env, body);
        switch (request.kind) {
            .transfer_two_trips => route_transfer_encode(&encoder, request),
            .read_all_shared_path => route_read_encode(&encoder, body),
            else => unreachable,
        }
    }
    result_write(env, call, .success, encoder.written());
}

/// The request a transfer's body names; it is in flight, or its client
/// has gone (the server may still be running it).
fn request_of_body(env: *Env, body: []const u8) *Request {
    assert(body.len == Request.body_len);
    assert(std.mem.startsWith(u8, body, Request.body_head));
    assert(std.mem.endsWith(u8, body, Request.body_tail));
    const tag = stdx.parse_uuid(body[Request.body_head.len..][0..32]).?;
    const request = request_get(env, @intCast(tag)).?;
    assert(request.state == .in_flight or request.state == .abandoned);
    return request;
}

/// Read `count` rows of one row set, at `pos`, as accounts; the
/// position after them.
fn rows_read(rows: []const u8, pos_in: usize, out: []AccountRow, count: u8) usize {
    assert(count <= out.len);
    const header = protocol.read_row_set_header(rows, pos_in).?;
    const row_count = protocol.read_row_count(rows, header.pos).?;
    assert(row_count.count == count);
    var pos = row_count.pos;
    for (out[0..count]) |*row| {
        var id: ?u128 = null;
        var account: Account = .{ .inventory = -1, .version = 0, .writer = 0 };
        for (header.columns[0..header.count]) |column| {
            const read = protocol.read_value(rows, pos).?;
            pos = read.pos;
            if (std.mem.eql(u8, column.name, "id")) id = stdx.parse_uuid(read.value.text).?;
            if (std.mem.eql(u8, column.name, "inventory")) account.inventory = read.value.integer;
            if (std.mem.eql(u8, column.name, "version")) account.version = read.value.integer;
            if (std.mem.eql(u8, column.name, "description")) {
                account.writer = writer_parse(read.value.text);
            }
        }
        assert(account.inventory >= 0);
        assert(account.version >= 1);
        row.* = .{ .index = account_index(id.?), .account = account };
    }
    return pos;
}

/// `[status_len][status][session][keep][write_count][rows]`: no session
/// change, and a refusal that writes nothing, so keeps nothing.
fn answer_head_encode(encoder: *Encoder, status: []const u8, write_count: u8) void {
    assert(App.Status.from_string(status) != null);
    if (!std.mem.eql(u8, status, "ok")) assert(write_count == 0);
    encoder.int(u16, @intCast(status.len));
    encoder.bytes(status);
    encoder.int(u8, @intFromEnum(protocol.SessionByte.none));
    encoder.int(u8, 0);
    encoder.int(u8, write_count);
    // Unstated: the server checks no row count.
    for (0..write_count) |_| {
        encoder.int(u8, @intFromEnum(protocol.RowsKind.unstated));
        encoder.int(u32, 0);
    }
}

/// `[dispatch_count][items]`: no dispatches, and the render's list
/// (protocol 19): the page as one html item, or no item for an
/// operation no render runs for (null).
fn answer_tail_encode(encoder: *Encoder, page: ?[]const u8) void {
    encoder.int(u8, 0);
    const html = page orelse return encoder.int(u8, 0);
    encoder.int(u8, 1);
    encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
    encoder.int(u32, @intCast(html.len));
    encoder.bytes(html);
}

fn taken_write_encode(encoder: *Encoder) void {
    encoder.int(u16, taken_sql.len);
    encoder.bytes(taken_sql);
    encoder.int(u8, 2);
    encoder.value_text(taken_email);
    encoder.value_text("x");
}

/// A transfer's route result, on two trips: `create_order`, the
/// request's tag as its body, and the source and target declared:
///   [operation][id 16 LE][body_len][body][query_count][declarations]
///   [key_count][keys]
fn route_transfer_encode(encoder: *Encoder, request: *const Request) void {
    encoder.int(u16, @intFromEnum(App.Operation.create_order));
    const id = account_id(request.transfer.source);
    std.mem.writeInt(u128, encoder.buffer[encoder.len..][0..16], id, .little);
    encoder.len += 16;
    var body_buffer: [Request.body_len]u8 = undefined;
    encoder.int(u16, Request.body_len);
    encoder.bytes(request.body(&body_buffer));
    encoder.int(u8, 2);
    for ([_]u8{ request.transfer.source, request.transfer.target }) |index| {
        encoder.int(u8, @intFromEnum(protocol.QueryMode.query));
        encoder.int(u16, account_sql.len);
        encoder.bytes(account_sql);
        encoder.int(u8, 1);
        encoder.value_hex(account_id(index));
    }
    encoder.int(u8, 2);
    for ([_][]const u8{ "source", "target" }) |key| {
        encoder.int(u8, @intCast(key.len));
        encoder.bytes(key);
        encoder.int(u8, @intFromEnum(protocol.QueryMode.query));
    }
}

/// A read of every account on two trips: `list_products`, as the
/// example's `route` and `prefetch` answer `?q=a`. The route result of
/// `accounts_path`, of a dashboard's one trip rerouted, and of a read on
/// a transfer's path, which carries on that request's body.
fn route_read_encode(encoder: *Encoder, body: []const u8) void {
    encoder.int(u16, @intFromEnum(App.Operation.list_products));
    @memset(encoder.buffer[encoder.len..][0..16], 0);
    encoder.len += 16;
    encoder.int(u16, @intCast(body.len));
    encoder.bytes(body);
    encoder.int(u8, 1);
    encoder.int(u8, @intFromEnum(protocol.QueryMode.query_all));
    encoder.int(u16, accounts_sql.len);
    encoder.bytes(accounts_sql);
    encoder.int(u8, 1);
    encoder.value_text(accounts_query);
    encoder.int(u8, 1);
    const key = "products";
    encoder.int(u8, key.len);
    encoder.bytes(key);
    encoder.int(u8, @intFromEnum(protocol.QueryMode.query_all));
}

fn result_write(env: *Env, call: Call, flag: protocol.ResultFlag, data: []const u8) void {
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    const len = protocol.build_result(&slot.response, call.request_id, flag, data).?;
    shm_process.call_answer(slot, call.assignment, env.process, @intCast(len));
}
