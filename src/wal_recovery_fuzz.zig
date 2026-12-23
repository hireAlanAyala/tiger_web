//! Recovery fuzzer: the log, the database and the start that reads
//! both, under everything that can come between a transaction and the
//! next start.
//!
//! A server's commit order is played on real files (SQLite and the
//! log, through `Wal.commit_prepared`), and between transactions the
//! schedule does what the world does: the process dies before the
//! entry is written, at COMMIT, or after it; the log stops taking
//! writes; the machine fails and each file keeps a prefix of its own;
//! the database is put back from a copy; the log is deleted, or is
//! another database's; recovery itself is cut off after any of its
//! steps. Then a server starts (`Wal.open`), and what it holds is
//! checked against what the database holds.
//!
//! The database is the oracle. Every transaction writes one row of
//! its own, so "did it commit" is read from SQLite, not assumed.
//! After every start:
//!
//! - no entry that dispatches, or commits the operation that resolves a
//!   dispatch, is in the log unless its transaction is in the database;
//! - every dispatch is resolved by one terminal entry at most, of one
//!   of the four kinds (I1: recovery finds no resolve of a dispatch
//!   already resolved);
//! - the dispatches held pending are exactly those of the entries the
//!   log holds that no terminal entry the log holds resolves: no worker
//!   runs for a transaction that is not in the database, and none
//!   counts as done unless its terminal entry is in the log;
//! - a committed worker transaction whose entry the log lacks is
//!   reported (the marker's entry is missing, or the numbering jumps);
//! - files of one history are never refused, and a log of another
//!   database always is, as is one holding an entry of a kind its
//!   format version does not have (it is not skipped).
//!
//! This is `docs/internal/selective-marker-model.py` on the real
//! implementation. It drives `wal.zig` and `storage.zig`; that the
//! server makes its transactions in the same order is what
//! `sim_sidecar_workers.zig` tests.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const constants = @import("framework/constants.zig");
const wal_mod = @import("framework/wal.zig");
const wt = @import("wal_testing.zig");
const pd = @import("framework/pending_dispatch.zig");
const Storage = @import("framework/storage.zig").SqliteStorageType(null);
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = stdx.PRNG;

const log = std.log.scoped(.fuzz);

const Operation = enum(u16) {
    root = 0,
    fuzz_write = 1,
    fuzz_worker = 2,

    pub fn from_string(name: []const u8) ?Operation {
        return std.meta.stringToEnum(Operation, name);
    }

    pub fn is_mutation(operation: Operation) bool {
        return operation != .root;
    }

    pub fn is_worker(operation: Operation) bool {
        return operation == .fuzz_worker;
    }
};

const Wal = wal_mod.WalType(Operation);

const lineage: u128 = 0x6c696e65616765;
const lineage_foreign: u128 = 0x666f726569676e;
const pending_max = constants.pending_dispatches_max;
const snapshots_max = 3;

/// One thing the schedule did that could be in the log.
const Tx = struct {
    /// Its row in the database, when it committed. Never reused. 0 for
    /// an entry of no transaction (`dead_dispatch`, `run_named_none`).
    txid: u64,
    op: u64,
    kind: Kind,
    /// The dispatch it resolves (any kind but `plain` and `dispatch`).
    completes: u64,
    /// It dispatches a worker of its own: `dispatch` always; the two
    /// kinds that commit an operation for a dispatch, sometimes (the
    /// operation a run named may dispatch the next worker).
    dispatches: bool,
    /// Where its entry ends in the log file; 0 when the log does not
    /// hold it (never written, cut, or lost).
    log_end: u64,
    /// With `run_ended`: the end it records (`EndKind`).
    end: EndKind = .none,
    /// A start kept it from a tail it set aside, written again after
    /// the cut (`Wal.tail_kept`), under a new op: an end kept so is the
    /// last of its dispatch's in that tail, and may follow none.
    rewritten: bool = false,

    /// The four terminal kinds, by `wal.EntryFlags`: 1 and 4 are written
    /// in the transaction of the operation submitted for the dispatch;
    /// 2 and 3 belong to no transaction.
    const Kind = enum {
        plain,
        dispatch,
        /// 1: the operation the run named committed.
        completion,
        /// 2: neither the operation the run named nor its failure
        /// operation committed.
        dead_dispatch,
        /// 3: the run named nothing.
        run_named_none,
        /// 4: the worker's failure operation committed.
        completion_failure,
        /// 5: how the run of a dispatch ended. Resolves nothing.
        run_ended,
    };

    fn in_transaction(kind: Kind) bool {
        return kind != .dead_dispatch and kind != .run_named_none and kind != .run_ended;
    }

    fn terminal(kind: Kind) bool {
        return kind != .plain and kind != .dispatch and kind != .run_ended;
    }

    fn worker(tx: *const Tx) bool {
        return tx.kind == .dispatch or tx.kind == .completion or
            tx.kind == .completion_failure;
    }
};

const Death = enum { none, before_log, at_commit, after_commit };

/// The end an entry 5 records, as this fuzzer writes them: the run
/// named an operation; it threw; its named operation failed for good,
/// what it named kept (only after a named end).
const EndKind = enum(u8) { none, named, threw, operation_failed };

const end_named_data = "{\"charge_id\":\"ch_1\"}";
const end_named: pd.PendingDispatch.Named = .{ .operation = 1, .id = 0xc4a7 };

fn end_of(kind: EndKind) pd.PendingDispatch.End {
    return switch (kind) {
        .none => unreachable,
        .named => .{ .named = end_named },
        .threw => .{ .failed = .{ .ended = .threw } },
        .operation_failed => .{ .failed = .{ .ended = .operation_failed, .named = end_named } },
    };
}

const Event = enum {
    plain,
    dispatch,
    complete,
    complete_failure,
    dead,
    named_none,
    run_ends,
    death,
    log_breaks,
    machine_fails,
    machine_fails_after_ends,
    snapshot,
    log_foreign,
    log_deleted,
    kind_unknown,
    restart,
};

const Stats = struct {
    transactions: u64 = 0,
    starts: u64 = 0,
    asides: u64 = 0,
    missing_reported: u64 = 0,
    refused: u64 = 0,
    recoveries_interrupted: u64 = 0,
    /// Worker entries the log could not take, rolled back.
    log_off_refused: u64 = 0,
    /// Entries 5 written, and dispatches started with the end one gave.
    runs_ended: u64 = 0,
    ends_recovered: u64 = 0,
    /// Starts that kept entries of a tail they set aside, and the
    /// entries.
    tails_kept: u64 = 0,
    entries_kept: u64 = 0,
};

const Env = struct {
    prng: *PRNG,
    dir: []const u8,
    db_buf: [160]u8 = undefined,
    db: [:0]const u8 = undefined,
    wal_buf: [160]u8 = undefined,
    wal_path: [:0]const u8 = undefined,
    storage: Storage = undefined,
    wal: Wal = undefined,
    recovered: Wal.PendingIndex = .{},
    /// The dispatches the running server holds pending, by op, and the
    /// end each has (from an entry 5), beside it.
    pending: [pending_max]u64 = undefined,
    pending_ends: [pending_max]EndKind = undefined,
    pending_len: u8 = 0,
    txs: std.ArrayList(Tx),
    txid_next: u64 = 1,
    /// Copies of the database, oldest first, all of this history.
    snapshots: u8 = 0,
    scratch: [wal_mod.entry_max]u8 = undefined,
    /// The log's file was swapped for one that takes no writes; the
    /// log learns it at its next write.
    log_broken: bool = false,
    stats: Stats = .{},

    fn path(env: *Env, buf: *[200]u8, comptime name: []const u8, n: usize) [:0]const u8 {
        return std.fmt.bufPrintZ(buf, "{s}/" ++ name, .{ env.dir, n }) catch unreachable;
    }

    fn log_size(env: *Env) u64 {
        const stat = std.fs.cwd().statFile(env.wal_path) catch return 0;
        return stat.size;
    }

    fn db_has(env: *Env, txid: u64) bool {
        const Row = struct { n: i64 };
        const row = env.storage.query(
            Row,
            "SELECT count(*) AS n FROM effects WHERE txid = ?1;",
            .{@as(i64, @intCast(txid))},
        ).?;
        return row.n == 1;
    }

    fn pending_remove(env: *Env, op: u64) void {
        for (env.pending[0..env.pending_len], 0..) |held, at| {
            if (held != op) continue;
            env.pending_len -= 1;
            env.pending[at] = env.pending[env.pending_len];
            env.pending_ends[at] = env.pending_ends[env.pending_len];
            return;
        }
    }
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 2_000;
    var prng = PRNG.from_seed(args.seed);

    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/tiger_wal_recovery_fuzz.{d}.{x}", .{
        std.os.linux.getpid(),
        args.seed,
    });
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};

    var env = Env{ .prng = &prng, .dir = dir, .txs = std.ArrayList(Tx).init(allocator) };
    defer env.txs.deinit();

    env.db = try std.fmt.bufPrintZ(&env.db_buf, "{s}/app.db", .{dir});
    env.wal_path = try std.fmt.bufPrintZ(&env.wal_buf, "{s}/app.db.wal", .{dir});

    log_before_database(&env);
    try start(&env);
    for (0..events_max) |_| try event(&env);
    stop(&env);

    log.info("wal recovery fuzz done: transactions={d} starts={d} set_aside={d} " ++
        "missing_reported={d} refused={d} recoveries_interrupted={d} log_off_refused={d} " ++
        "runs_ended={d} ends_recovered={d} tails_kept={d} entries_kept={d}", .{
        env.stats.transactions,
        env.stats.starts,
        env.stats.asides,
        env.stats.missing_reported,
        env.stats.refused,
        env.stats.recoveries_interrupted,
        env.stats.log_off_refused,
        env.stats.runs_ended,
        env.stats.ends_recovered,
        env.stats.tails_kept,
        env.stats.entries_kept,
    });
    // Generator-coverage gate: a run of this length that never set an
    // entry aside, reported a hole or refused a log tested nothing.
    if (events_max >= 1_000) {
        assert(env.stats.asides > 0);
        assert(env.stats.missing_reported > 0);
        assert(env.stats.refused > 0);
        // Entries 5 were written and read back.
        assert(env.stats.runs_ended > 0);
        assert(env.stats.ends_recovered > 0);
        assert(env.stats.recoveries_interrupted > 0);
        // A machine failure took a worker's transaction from the
        // database and left entries of no transaction after it.
        assert(env.stats.tails_kept > 0);
    }
}

/// A log is at the path before the database has ever been a
/// server's: refused, and the database is not given a lineage.
fn log_before_database(env: *Env) void {
    {
        var wal = Wal.init(env.wal_path, null, .{
            .lineage = lineage_foreign,
            .marker_op = 0,
            .marker_checksum = 0,
        }) catch unreachable;
        wal.deinit();
    }
    var storage = Storage.init(env.db) catch unreachable;
    defer storage.deinit();

    if (Wal.open(env.wal_path, null, &storage, lineage)) |_| {
        @panic("a log beside a database that never had one was accepted");
    } else |err| switch (err) {
        error.DatabaseNotOfThisLog => {},
        else => @panic("refused, but not as a log without its database"),
    }
    assert((storage.log_identity_read() catch unreachable) == null);
    env.stats.refused += 1;
    wt.remove(env.wal_path);
}

fn event(env: *Env) !void {
    const prng = env.prng;
    switch (prng.enum_weighted(Event, .{
        .plain = 30,
        .dispatch = 25,
        .complete = 14,
        .complete_failure = 6,
        .dead = 3,
        .named_none = 3,
        .run_ends = 6,
        .death = 8,
        .log_breaks = 2,
        .machine_fails = 4,
        .machine_fails_after_ends = 2,
        .snapshot = 4,
        .log_foreign = 1,
        .log_deleted = 1,
        .kind_unknown = 1,
        .restart = 2,
    })) {
        .plain => try transact(env, .plain, .none),
        .dispatch => try transact(env, .dispatch, .none),
        .complete => try transact(env, .completion, .none),
        .complete_failure => try transact(env, .completion_failure, .none),
        .dead => try dispatch_end(env, .dead_dispatch),
        .named_none => try dispatch_end(env, .run_named_none),
        .run_ends => try run_ended(env),
        .death => {
            const kind = prng.enum_uniform(Tx.Kind);
            const death = prng.enum_uniform(Death);
            if (!Tx.in_transaction(kind) or death == .none) return;
            try transact(env, kind, death);
        },
        .log_breaks => {
            const full = try std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0);
            defer std.posix.close(full);

            try std.posix.dup2(full, env.wal.fd);
            env.log_broken = true;
        },
        .machine_fails => try machine_fails(env),
        .machine_fails_after_ends => try machine_fails_after_ends(env),
        .snapshot => try snapshot(env),
        .log_foreign => try log_foreign(env),
        .kind_unknown => try log_kind_unknown(env),
        .log_deleted => {
            stop(env);
            wt.remove(env.wal_path);
            for (env.txs.items) |*tx| tx.log_end = 0;
            try start(env);
        },
        .restart => {
            stop(env);
            try start(env);
        },
    }
}

/// One transaction, in the order a server makes it: the SQL, the
/// entry (the marker first, when it is a worker's), the COMMIT.
fn transact(env: *Env, kind: Tx.Kind, death: Death) !void {
    assert(Tx.in_transaction(kind));
    const terminal = Tx.terminal(kind);
    if (terminal and env.pending_len == 0) return;
    // An operation submitted for a dispatch takes its place in the
    // index when it dispatches: there is room for it.
    const dispatches = kind == .dispatch or (terminal and env.prng.boolean());
    if (kind == .dispatch and env.pending_len == pending_max) return;
    // While the log is off the server makes no worker transaction: it
    // refuses a handle that dispatches (`dispatches_have_log`) and
    // submits nothing for a run that ended (`Workers.submitted_start`).
    // The one whose own write turns the log off is rolled back
    // (`Wal.commit_prepared`, below).
    if (env.wal.disabled and (dispatches or terminal)) return;
    const completes: u64 = if (terminal)
        env.pending[env.prng.index(env.pending[0..env.pending_len])]
    else
        0;

    const txid = env.txid_next;
    env.txid_next += 1;
    env.storage.begin();
    assert(env.storage.execute(
        "INSERT INTO effects (txid) VALUES (?1);",
        .{@as(i64, @intCast(txid))},
    ));
    if (death == .before_log) {
        env.storage.rollback();
        stop(env);
        return start(env);
    }

    const dispatch = dispatch_section();
    const op = env.wal.op;
    switch (kind) {
        .plain => env.wal.prepare_writes(.fuzz_write, 1, "", 0, "", 0, null, &env.scratch),
        .dispatch => env.wal.prepare_writes(
            .fuzz_write,
            1,
            "",
            0,
            &dispatch,
            1,
            null,
            &env.scratch,
        ),
        .completion, .completion_failure => env.wal.prepare_completion(
            .fuzz_write,
            1,
            "",
            0,
            if (dispatches) &dispatch else "",
            @intFromBool(dispatches),
            .{ .op = completes, .index = 0 },
            if (kind == .completion) .completion else .completion_failure,
            null,
            &env.scratch,
        ),
        .dead_dispatch, .run_named_none, .run_ended => unreachable,
    }
    switch (env.wal.commit_prepared(&env.storage, &env.scratch)) {
        .written => {},
        // A worker entry whose own write failed: nothing of it commits.
        .log_off => {
            assert(dispatches or terminal);
            assert(env.wal.disabled);
            env.wal.transaction_rolled_back();
            env.storage.rollback();
            env.stats.log_off_refused += 1;
            return;
        },
        .marker_refused => unreachable,
    }
    try env.txs.append(.{
        .txid = txid,
        .op = op,
        .kind = kind,
        .completes = completes,
        .dispatches = dispatches,
        .log_end = if (env.wal.disabled) 0 else env.log_size(),
    });
    env.stats.transactions += 1;

    if (death == .at_commit) {
        // The process ends with the transaction open: SQLite drops it.
        env.storage.rollback();
        stop(env);
        return start(env);
    }
    env.storage.commit();
    env.wal.transaction_committed();
    if (terminal) env.pending_remove(completes);
    if (dispatches) {
        assert(env.pending_len < pending_max);
        env.pending[env.pending_len] = op;
        env.pending_ends[env.pending_len] = .none;
        env.pending_len += 1;
    }
    if (death == .after_commit) {
        stop(env);
        return start(env);
    }
}

/// A dispatch's end with no operation committed for it: its run named
/// none, or what it named and its failure operation both failed. An
/// entry outside any transaction.
fn dispatch_end(env: *Env, kind: Tx.Kind) !void {
    assert(!Tx.in_transaction(kind));
    if (env.pending_len == 0) return;
    // While the log is off nothing is resolved (`Workers.submitted_start`).
    if (env.wal.disabled) return;
    const completes = env.pending[env.prng.index(env.pending[0..env.pending_len])];
    const op = env.wal.op;
    // As a server of version 4 wrote it, which this log's writes no
    // longer do: on a file that takes writes.
    if (kind == .dead_dispatch and env.log_broken) return;
    switch (kind) {
        .dead_dispatch => wt.append_dead_dispatch(
            &env.wal,
            .fuzz_worker,
            1,
            .{ .op = completes, .index = 0 },
        ),
        .run_named_none => env.wal.append_dispatch_end(
            .fuzz_worker,
            1,
            .{ .op = completes, .index = 0 },
            .run_named_none,
            &env.scratch,
        ),
        else => unreachable,
    }
    try env.txs.append(.{
        .txid = 0,
        .op = op,
        .kind = kind,
        .completes = completes,
        .dispatches = false,
        .log_end = if (env.wal.disabled) 0 else env.log_size(),
    });
    env.pending_remove(completes);
}

/// How the run of a pending dispatch ended, an entry of no transaction
/// (entry 5): a first end, or, after a named one, its operation failing
/// for good. Written while the log is off too: it takes its place
/// unwritten.
fn run_ended(env: *Env) !void {
    if (env.pending_len == 0) return;
    const at = env.prng.index(env.pending[0..env.pending_len]);
    const end: EndKind = switch (env.pending_ends[at]) {
        .none => if (env.prng.boolean()) .named else .threw,
        .named => .operation_failed,
        .threw, .operation_failed => return,
    };
    const op = env.wal.op;
    const data: []const u8 = if (end == .threw) "" else end_named_data;
    env.wal.append_run_ended(
        .fuzz_worker,
        1,
        .{ .op = env.pending[at], .index = 0 },
        .{ .reference = 0x7e5, .end = end_of(end), .data = data },
        &env.scratch,
    );
    env.pending_ends[at] = end;
    try env.txs.append(.{
        .txid = 0,
        .op = op,
        .kind = .run_ended,
        .completes = env.pending[at],
        .dispatches = false,
        .log_end = if (env.wal.disabled) 0 else env.log_size(),
        .end = end,
    });
    env.stats.runs_ended += 1;
}

fn dispatch_section() [1 + 11 + 2 + pd.dispatch_args_id_size]u8 {
    const name = "fuzz_worker";
    var section: [1 + name.len + 2 + pd.dispatch_args_id_size]u8 = undefined;
    section[0] = name.len;
    stdx.copy_disjoint(.exact, u8, section[1..][0..name.len], name);
    std.mem.writeInt(u16, section[1 + name.len ..][0..2], pd.dispatch_args_id_size, .big);
    @memset(section[1 + name.len + 2 ..], 7);
    return section;
}

/// A copy of the database as it is now. It is taken between two
/// processes: the last connection's close leaves all of the database
/// in its one file.
fn snapshot(env: *Env) !void {
    stop(env);
    var buf: [200]u8 = undefined;
    if (env.snapshots == snapshots_max) {
        // The oldest goes; the others move down.
        for (1..snapshots_max) |n| {
            var from_buf: [200]u8 = undefined;
            const from = env.path(&from_buf, "snapshot-{d}.db", n);
            std.fs.cwd().rename(from, env.path(&buf, "snapshot-{d}.db", n - 1)) catch unreachable;
        }
        env.snapshots -= 1;
    }
    var journal_buf: [200]u8 = undefined;
    const journal = std.fmt.bufPrint(&journal_buf, "{s}-wal", .{env.db}) catch unreachable;
    if (std.fs.cwd().statFile(journal)) |stat| assert(stat.size == 0) else |_| {}
    const to = env.path(&buf, "snapshot-{d}.db", env.snapshots);
    try std.fs.cwd().copyFile(env.db, std.fs.cwd(), to, .{});
    env.snapshots += 1;
    try start(env);
}

/// The machine fails. The database is what one of its copies holds
/// (a prefix of its commits), or as it is; the log keeps a prefix of
/// its bytes, which may end inside an entry.
fn machine_fails(env: *Env) !void {
    const restored: ?u8 = if (env.snapshots > 0 and env.prng.boolean())
        env.prng.range_inclusive(u8, 0, env.snapshots - 1)
    else
        null;
    try machine_fails_with(env, restored, env.prng.boolean());
}

/// The machine fails, and the database is its copy `restored` (or as it
/// is), and the log is cut at a random byte when `log_cut`.
fn machine_fails_with(env: *Env, restored: ?u8, log_cut: bool) !void {
    stop(env);
    if (restored) |n| {
        assert(n < env.snapshots);
        var buf: [200]u8 = undefined;
        const from = env.path(&buf, "snapshot-{d}.db", n);
        inline for (.{ "", "-wal", "-shm" }) |suffix| {
            var db_buf: [200]u8 = undefined;
            const file = std.fmt.bufPrint(&db_buf, "{s}{s}", .{ env.db, suffix }) catch unreachable;
            std.fs.cwd().deleteFile(file) catch {};
        }
        try std.fs.cwd().copyFile(from, std.fs.cwd(), env.db, .{});
        // Copies taken after this one are of a future that is gone.
        env.snapshots = n + 1;
    }
    const size = env.log_size();
    if (size > 0 and log_cut) {
        const keep = env.prng.range_inclusive(u64, 0, size);
        const file = try std.fs.cwd().openFile(env.wal_path, .{ .mode = .read_write });
        defer file.close();

        try file.setEndPos(keep);
    }
    try start(env);
}

/// The case a start keeps entries of a tail for (`Wal.tail_kept`), made
/// on purpose, as it needs several events in order: the database is
/// synced (a copy is taken), a worker's transaction commits after it,
/// then runs of dispatches from before it end or name none (entries of
/// no transaction), and the machine fails: the database loses the
/// transaction, and the log, which synced its entry before COMMIT,
/// keeps everything.
fn machine_fails_after_ends(env: *Env) !void {
    if (env.pending_len == 0) return;
    try snapshot(env);
    try transact(env, if (env.prng.boolean()) .dispatch else .completion, .none);
    for (0..env.prng.range_inclusive(u8, 1, 3)) |_| {
        if (env.prng.boolean()) try run_ended(env) else try dispatch_end(env, .run_named_none);
    }
    try machine_fails_with(env, env.snapshots - 1, false);
}

/// Another database's log is where this one's should be: refused,
/// and nothing of either is changed. The right one is put back.
fn log_foreign(env: *Env) !void {
    stop(env);
    var keep_buf: [200]u8 = undefined;
    const keep = env.path(&keep_buf, "kept-{d}.wal", 0);
    const had_log = env.log_size() > 0;
    if (had_log) try std.fs.cwd().rename(env.wal_path, keep);
    {
        var marker = wt.Marker{};
        var foreign = marker.identity();
        foreign.lineage = lineage_foreign;
        var wal = Wal.init(env.wal_path, null, foreign) catch unreachable;
        for (0..env.prng.range_inclusive(u8, 0, 3)) |_| {
            wt.append_writes(&wal, &marker, .fuzz_write, 1, "", 0, "", 0, &env.scratch);
        }
        wal.deinit();
    }
    const size_foreign = env.log_size();

    env.storage = try Storage.init(env.db);
    if (Wal.open(env.wal_path, null, &env.storage, lineage)) |_| {
        @panic("the log of another database was accepted");
    } else |err| switch (err) {
        error.LineageMismatch => {},
        else => @panic("refused, but not as another database's log"),
    }
    assert(env.log_size() == size_foreign);
    env.storage.deinit();
    env.stats.refused += 1;

    try std.fs.cwd().deleteFile(env.wal_path);
    if (had_log) try std.fs.cwd().rename(keep, env.wal_path);
    try start(env);
}

/// A server of another build left the log's last entry of a kind its
/// format version does not have: the start is refused, the entry not
/// skipped, and neither file is changed. The log is put back.
fn log_kind_unknown(env: *Env) !void {
    // A start first: the log is then the whole entries it kept.
    stop(env);
    try start(env);
    stop(env);
    const size = env.log_size();
    const last = for (env.txs.items) |*tx| {
        if (tx.log_end == size) break tx.op;
    } else return start(env);

    var keep_buf: [200]u8 = undefined;
    const keep = env.path(&keep_buf, "kept-{d}.wal", 1);
    try std.fs.cwd().copyFile(env.wal_path, std.fs.cwd(), keep, .{});
    // Past the last kind of this version: `run_ended`, which version 5
    // added, is not one (until then this drew it now and then, and the
    // start took the entry as the kind it is).
    const flags = env.prng.range_inclusive(
        u8,
        @intFromEnum(wal_mod.EntryFlags.run_ended) + 1,
        std.math.maxInt(u8),
    );
    comptime assert(!wal_mod.entry_kind_known(
        wal_mod.format_version,
        @intFromEnum(wal_mod.EntryFlags.run_ended) + 1,
    ));
    // Its checksum is made to match. The marker is not this log's
    // database's, and is not used.
    var marker = wt.Marker{};
    try wt.log_rewrite(env.wal_path, &marker, .{ .kind = .{ .op = last, .flags = flags } });
    const size_unknown = env.log_size();

    env.storage = try Storage.init(env.db);
    const identity = env.storage.log_identity_read() catch unreachable;
    if (Wal.open(env.wal_path, null, &env.storage, lineage)) |_| {
        @panic("an entry of a kind its version does not have was read");
    } else |err| switch (err) {
        error.EntryKindUnknown => {},
        else => @panic("refused, but not for the entry's kind"),
    }
    assert(env.log_size() == size_unknown);
    assert(std.meta.eql(identity, env.storage.log_identity_read() catch unreachable));
    env.storage.deinit();
    env.stats.refused += 1;

    try std.fs.cwd().deleteFile(env.wal_path);
    try std.fs.cwd().rename(keep, env.wal_path);
    try start(env);
}

/// The process ends: nothing in memory is kept.
fn stop(env: *Env) void {
    env.wal.deinit();
    env.storage.deinit();
}

/// A server starts on the database and the log as they are.
fn start(env: *Env) !void {
    env.storage = try Storage.init(env.db);
    env.storage.script_execute("CREATE TABLE IF NOT EXISTS effects (txid INTEGER PRIMARY KEY);");

    recovery_interrupt(env);

    env.recovered = .{};
    env.log_broken = false;
    const size_before = env.log_size();
    env.wal = Wal.open(env.wal_path, &env.recovered, &env.storage, lineage) catch |err| {
        std.debug.panic("files of one history were refused: {}", .{err});
    };
    env.stats.starts += 1;
    if (env.wal.recovery.aside_bytes > 0) env.stats.asides += 1;
    if (env.wal.recovery.tail_kept > 0) {
        env.stats.tails_kept += 1;
        env.stats.entries_kept += env.wal.recovery.tail_kept;
    }

    // What the log holds now is what is left of its bytes: what came
    // before the cut, and the entries kept from the tail after it.
    const aside_bytes = env.wal.recovery.aside_bytes;
    // A log begun now (none was there, or its root was cut short) holds
    // its root: nothing of it was cut.
    const cut = if (aside_bytes > 0) size_before - aside_bytes else env.log_size();
    assert(env.log_size() == cut + env.wal.recovery.tail_kept_bytes);
    assert(env.wal.size == env.log_size());
    var expected_kept: [pending_max]usize = undefined;
    const expected_kept_count = if (env.wal.recovery.aside_op != 0)
        tail_kept_expected(env, cut, size_before, &expected_kept)
    else
        0;
    assert(expected_kept_count == env.wal.recovery.tail_kept);
    tail_kept_apply(env, cut, env.log_size());
    for (expected_kept[0..expected_kept_count]) |at| assert(env.txs.items[at].rewritten);
    env.pending_len = env.recovered.len;
    for (env.recovered.entries[0..env.recovered.len], 0..) |*held, at| {
        env.pending[at] = held.id.op;
        env.pending_ends[at] = if (held.state == .ended) switch (held.end) {
            .none => unreachable,
            .named => .named,
            .failed => |failed| if (failed.named == null) .threw else .operation_failed,
        } else .none;
        if (held.state == .ended) env.stats.ends_recovered += 1;
    }
    verify(env);
}

/// Sometimes the start before this one died inside recovery, after
/// any number of the steps of setting a tail aside. Where the tail
/// begins is learned from a recovery of a copy of the log.
fn recovery_interrupt(env: *Env) void {
    if (!env.prng.chance(stdx.PRNG.ratio(3, 10))) return;
    const identity = (env.storage.log_identity_read() catch unreachable) orelse return;
    const size = env.log_size();
    if (size == 0) return;

    var buf: [200]u8 = undefined;
    const trial = env.path(&buf, "trial-{d}.wal", 0);
    wt.remove(trial);
    defer wt.remove(trial);

    std.fs.cwd().copyFile(env.wal_path, std.fs.cwd(), trial, .{}) catch unreachable;
    var wal = Wal.init(trial, null, .{
        .lineage = identity.lineage,
        .marker_op = identity.marker_op,
        .marker_checksum = identity.marker_checksum,
    }) catch unreachable;
    const aside_bytes = wal.recovery.aside_bytes;
    // What it wrote back after the cut, the last thing in the copy.
    const kept = &tail_kept_buffer;
    const kept_len: usize = @intCast(wal.recovery.tail_kept_bytes);
    if (kept_len > 0) {
        const file = std.fs.cwd().openFile(trial, .{}) catch unreachable;
        defer file.close();

        const at = size - aside_bytes;
        assert((file.preadAll(kept[0..kept_len], at) catch unreachable) == kept_len);
    }
    wal.deinit();
    if (aside_bytes == 0) return;
    if (size - aside_bytes < @sizeOf(Wal.RootEntry)) return;

    const steps = env.prng.range_inclusive(usize, 0, wal_mod.set_aside_steps.len);
    const cut = size - aside_bytes;
    Wal.set_aside(env.wal_path, cut, size, kept[0..kept_len], steps) catch unreachable;
    env.stats.recoveries_interrupted += 1;
    const rewrite = std.mem.indexOfScalar(
        wal_mod.SetAsideStep,
        &wal_mod.set_aside_steps,
        .log_rewrite,
    ).?;
    // The kept entries are written over the tail: what follows them no
    // longer chains, and the next start sets it aside.
    if (steps > rewrite) tail_kept_apply(env, cut, cut + kept_len);
}

/// What a start that set aside a tail beginning with a worker entry
/// whose transaction is not in the database must keep of it
/// (`Wal.tail_kept`): of the tail's entries of no transaction about a
/// dispatch the entries before the cut leave unresolved, the last of
/// each (a resolution is final). Their places in `env.txs`, into `at`.
/// Without them a run that ended so, before a machine failure that took
/// a later transaction, ends `no_answer` at the start.
fn tail_kept_expected(env: *Env, cut: u64, size: u64, at: *[pending_max]usize) usize {
    var unresolved: [pending_max]u64 = undefined;
    var unresolved_len: usize = 0;
    for (env.txs.items) |*tx| {
        if (tx.log_end == 0 or tx.log_end > cut) continue;
        if (Tx.terminal(tx.kind)) {
            const index = std.mem.indexOfScalar(u64, unresolved[0..unresolved_len], tx.completes).?;
            unresolved_len -= 1;
            unresolved[index] = unresolved[unresolved_len];
        }
        if (tx.dispatches) {
            unresolved[unresolved_len] = tx.op;
            unresolved_len += 1;
        }
    }
    var last: [pending_max]?usize = [_]?usize{null} ** pending_max;
    var final: [pending_max]bool = [_]bool{false} ** pending_max;
    for (env.txs.items, 0..) |*tx, tx_at| {
        if (tx.log_end <= cut or tx.log_end > size) continue;
        if (Tx.in_transaction(tx.kind)) continue;
        const index = std.mem.indexOfScalar(u64, unresolved[0..unresolved_len], tx.completes) orelse
            continue;
        if (final[index]) continue;
        last[index] = tx_at;
        final[index] = tx.kind != .run_ended;
    }
    var count: usize = 0;
    for (last[0..unresolved_len]) |tx_at| {
        at[count] = tx_at orelse continue;
        count += 1;
    }
    return count;
}

/// What a recovery of a copy wrote back after the cut (`recovery_interrupt`).
var tail_kept_buffer: [
    @as(usize, pending_max) * (@sizeOf(wal_mod.EntryHeader) + wal_mod.RunEnded.size_max)
]u8 = undefined;

/// After entries of a tail were written back at `cut` (`Wal.tail_kept`),
/// up to `end`: the transactions of the tail are gone from the log, and
/// so are its entries of no transaction but the ones kept, each the
/// last in the tail of its dispatch's, of its kind and end. Those are
/// found in the log again, under their new places.
fn tail_kept_apply(env: *Env, cut: u64, end: u64) void {
    const file = std.fs.cwd().openFile(env.wal_path, .{}) catch unreachable;
    defer file.close();

    var tail_first: usize = env.txs.items.len;
    for (env.txs.items, 0..) |*tx, at| {
        if (tx.log_end <= cut) continue;
        tail_first = @min(tail_first, at);
    }
    var kept: [pending_max]struct { at: usize, op: u64, log_end: u64 } = undefined;
    var kept_count: usize = 0;
    var offset = cut;
    while (offset < end) {
        var bytes: [@sizeOf(wal_mod.EntryHeader)]u8 = undefined;
        assert((file.preadAll(&bytes, offset) catch unreachable) == bytes.len);
        const header = std.mem.bytesToValue(wal_mod.EntryHeader, &bytes);
        offset += header.entry_len;
        const kind: Tx.Kind = switch (header.entry_flags) {
            .dead_dispatch => .dead_dispatch,
            .run_named_none => .run_named_none,
            .run_ended => .run_ended,
            else => unreachable,
        };
        var end_kind: EndKind = .none;
        if (kind == .run_ended) {
            var body: [wal_mod.RunEnded.size_max]u8 = undefined;
            const body_len = header.entry_len - @sizeOf(wal_mod.EntryHeader);
            assert((file.preadAll(body[0..body_len], offset - body_len) catch unreachable) ==
                body_len);
            const ended = wal_mod.RunEnded.read(body[0..body_len]).?;
            end_kind = switch (ended.end) {
                .none => unreachable,
                .named => .named,
                .failed => |failed| if (failed.named == null) .threw else .operation_failed,
            };
        }
        // The last of the tail's with its kind, dispatch and end.
        var at = env.txs.items.len;
        while (at > tail_first) {
            at -= 1;
            const tx = &env.txs.items[at];
            if (tx.log_end <= cut) continue;
            const same = tx.kind == kind and tx.completes == header.completes_op and
                tx.end == end_kind;
            if (same) break;
        } else unreachable;
        kept[kept_count] = .{ .at = at, .op = header.op, .log_end = offset };
        kept_count += 1;
    }
    assert(offset == end);
    for (env.txs.items) |*tx| {
        if (tx.log_end > cut) tx.log_end = 0;
    }
    for (kept[0..kept_count]) |entry| {
        const tx = &env.txs.items[entry.at];
        tx.op = entry.op;
        tx.log_end = entry.log_end;
        tx.rewritten = true;
    }
}

/// What the server holds after a start, against what the database
/// holds.
fn verify(env: *Env) void {
    const identity = (env.storage.log_identity_read() catch unreachable).?;
    assert(identity.lineage == lineage);
    assert(env.wal.op > identity.marker_op);

    var expected: [pending_max]u64 = undefined;
    var expected_ends: [pending_max]EndKind = undefined;
    var expected_len: u8 = 0;
    var missing = false;
    for (env.txs.items) |*tx| {
        const in_log = tx.log_end != 0;
        const in_db = Tx.in_transaction(tx.kind) and env.db_has(tx.txid);
        // No worker entry is in the log unless the database holds
        // its transaction.
        if (in_log and tx.worker()) assert(in_db);
        if (!in_log and tx.worker() and in_db) missing = true;
        if (!in_log) continue;

        assert(env.wal.op > tx.op);
        if (tx.kind == .run_ended) {
            // I3: the end the log holds, the last one kept: a first, or
            // a named end failing for good.
            const at = std.mem.indexOfScalar(u64, expected[0..expected_len], tx.completes).?;
            switch (tx.end) {
                .named, .threw => assert(expected_ends[at] == .none),
                // A named end before it may have been in the same tail,
                // and not kept.
                .operation_failed => assert(expected_ends[at] == .named or
                    (tx.rewritten and expected_ends[at] == .none)),
                .none => unreachable,
            }
            expected_ends[at] = tx.end;
            continue;
        }
        if (Tx.terminal(tx.kind)) {
            // I1: what it resolves is unresolved, its dispatch's entry
            // in the log before it.
            const at = std.mem.indexOfScalar(u64, expected[0..expected_len], tx.completes).?;
            expected_len -= 1;
            expected[at] = expected[expected_len];
            expected_ends[at] = expected_ends[expected_len];
        }
        if (tx.dispatches) {
            assert(expected_len < pending_max);
            expected[expected_len] = tx.op;
            expected_ends[expected_len] = .none;
            expected_len += 1;
        }
    }
    assert(env.wal.recovery.resolves_unmatched == 0);

    // Pending is exactly what those entries say: the dispatches with
    // no terminal entry.
    assert(env.pending_len == expected_len);
    for (expected[0..expected_len], expected_ends[0..expected_len]) |op, end| {
        const at = std.mem.indexOfScalar(u64, env.pending[0..env.pending_len], op).?;
        // Each pending dispatch with the end its last entry 5 kept.
        assert(env.pending_ends[at] == end);
        const held = env.recovered.find(.{ .op = op, .index = 0 }).?;
        if (end == .none) {
            assert(held.state == .pending);
        } else {
            const data: []const u8 = if (end == .threw) "" else end_named_data;
            assert(held.state == .ended);
            assert(std.mem.eql(u8, held.end_data_slice(), data));
            assert(held.reference == 0x7e5);
        }
    }
    for (env.pending[0..env.pending_len]) |op| {
        assert(std.mem.indexOfScalar(u64, expected[0..expected_len], op) != null);
    }

    // Committed worker work the log lacks is said, at every start.
    if (missing) {
        assert(env.wal.recovery.marker_missing or env.wal.recovery.gaps > 0);
        env.stats.missing_reported += 1;
    }
}
