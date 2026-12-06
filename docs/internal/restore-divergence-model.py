# A model of backups, restores and histories that part: what a start
# does with a database and a log that were not last written together.
#
# It extends selective-marker-model.py (same assumptions A1 to A4, same
# server: a marker for worker transactions, the uncommitted worker tail
# set aside at a start) with what that model has one line for:
#
#   - a pair of copies taken while the server runs, in either order;
#   - both files put back, or one of them;
#   - a copy that is started somewhere else and runs on, after which a
#     file of one is put beside a file of the other (two histories of
#     one lineage, with the same numbers for different entries).
#
# All files here are of one lineage: the lineage comparison the server
# makes cannot tell them apart.
#
# Checked at every step, by an entry's identity and not by its number
# (numbers are what two histories share):
#   G1  A worker runs only for a dispatch whose transaction is in the
#       database.
#   G2  A dispatch is held as completed only if its completion's writes
#       are in the database (or it was given up on).
#   G3  A worker transaction in the database and missing from the log
#       is reported at the next start.
#   G4  A start on files of one history is not refused.
#
# Two servers are compared:
#   "as built"  the server as it is (2026-12-05).
#   "runs"      a candidate, NOT built: every start writes one entry to
#               the log and one row to the database, naming the run
#               (a random id), the run before it, and the number the
#               run began at. Nothing is written per request. A start
#               refuses when the two files' runs cannot be one chain.
#
# Run: python3 docs/internal/restore-divergence-model.py [schedules]

import random, sys

class Violation(Exception): pass
class Refused(Exception): pass
class CrashInStart(Exception): pass

P = dict(log_fails=0.004, commit_fails=0.01)
tokens = [0]
def token():
    tokens[0] += 1
    return tokens[0]

# What really happened, kept beside the files and read by no server:
# every start begins an epoch, which remembers the epoch before it and
# what each file held when it began. An entry carries its epoch.
epochs = {}

class World:
    def __init__(self, rng, variant, db=(), log=()):
        self.rng = rng; self.variant = variant
        self.db = list(db)      # committed transactions, in order
        self.log = list(log)    # entries, in order
        self.log_off = False
        self.op = 1
        self.pending = {}       # (op, i) -> [state, token of the entry that dispatched it]
        self.resolved = {}      # (op, i) -> token of the completion's entry, None if given up
        self.last_report = None
        self.lost_reported = set()
        self.epoch = None

    def marker(self):
        for tx in reversed(self.db):
            if tx["kind"] in ("D", "C"): return (tx["op"], tx["token"])
        return (0, None)
    def in_db(self, tok):
        return any(tx["token"] == tok for tx in self.db)
    def runs(self):
        return [tx for tx in self.db if tx["kind"] == "R"]

    # ---- one mutation: SQL ok -> log -> COMMIT -> memory
    def mutate(self, kind, completes=None, crash=None):
        op = self.op
        n = self.rng.choice((1, 1, 2)) if kind == "D" else (self.rng.choice((0, 0, 1)) if kind == "C" else 0)
        entry = dict(op=op, kind=kind, token=token(), completes=completes, epoch=self.epoch,
                     dispatches=[(op, i) for i in range(n)])
        if not self.log_off:
            if self.rng.random() < P["log_fails"]: self.log_off = True
            else: self.log.append(entry)
        self.op += 1
        if crash == "before_commit": return self.start()
        if self.rng.random() < P["commit_fails"]: return self.start()
        self.db.append(entry)
        if crash == "after_commit": return self.start()
        if kind == "C":
            self.pending.pop(completes, None); self.resolved[completes] = entry["token"]
        for did in entry["dispatches"]: self.pending[did] = ["pending", entry["token"]]

    def worker_step(self):
        ids = [d for d, s in self.pending.items() if s[0] == "pending"]
        if ids:
            did = self.rng.choice(ids)
            if not self.in_db(self.pending[did][1]):
                raise Violation("G1")
            self.pending[did][0] = "running"
            return
        ids = [d for d, s in self.pending.items() if s[0] == "running"]
        if ids:
            did = self.rng.choice(ids)
            if self.rng.random() < 0.08:
                if not self.log_off:
                    self.log.append(dict(op=self.op, kind="X", token=token(), completes=did,
                                         epoch=self.epoch, dispatches=[]))
                self.op += 1
                self.pending.pop(did, None); self.resolved[did] = None
            else:
                self.mutate("C", completes=did,
                            crash=self.rng.choice((None,) * 12 + ("before_commit", "after_commit")))

    def machine_failure(self):
        cut = self.rng.randint(max(0, len(self.db) - 6), len(self.db)); del self.db[cut:]
        cut = self.rng.randint(max(0, len(self.log) - 6), len(self.log)); del self.log[cut:]
        self.start()

    def step(self):
        r = self.rng.random()
        if r < 0.32: self.mutate("P", crash=self.rng.choice((None,) * 30 + ("before_commit", "after_commit")))
        elif r < 0.52: self.mutate("D", crash=self.rng.choice((None,) * 12 + ("before_commit", "after_commit")))
        elif r < 0.95: self.worker_step()
        elif r < 0.98: self.start()
        else: self.machine_failure()
    def run(self, steps):
        for _ in range(steps): self.step()

    # ---- a start
    def start(self):
        self.pending = {}; self.resolved = {}; self.log_off = False
        before = self.epoch; self.epoch = token()
        crashes = 0
        while True:
            try:
                self.recover(self.rng.random() < 0.3 and crashes < 3); break
            except CrashInStart: crashes += 1
        epochs[self.epoch] = dict(parent=before, db={tx["token"] for tx in self.db},
                                  log={e["token"] for e in self.log})
        self.check_after_start()

    def runs_check(self, m_op):
        # The candidate's comparison of the two files' runs.
        D = self.runs(); index = {tx["run"]: i for i, tx in enumerate(D)}
        known = -1; tail_op = None
        for e in self.log:
            if e["kind"] == "S":
                if e["run"] in index:
                    i = index[e["run"]]
                    # A run both files know has one predecessor, and
                    # the log meets the runs in the database's order,
                    # none of them after a run the database never saw.
                    if tail_op is not None or i <= known or D[i]["prev"] != e["prev"]:
                        raise Refused()
                    known = i
                elif tail_op is None:
                    # From here on the log is of runs the database
                    # does not know: the database is the older file.
                    tail_op = e["op"]
            elif tail_op is None:
                # An entry of a run the database knows is numbered
                # before the next run the database knows began.
                if known + 1 < len(D) and e["op"] >= D[known + 1]["op"]: raise Refused()
        # The database saw none of those runs: its marker cannot name
        # an entry made in them.
        if tail_op is not None and m_op >= tail_op: raise Refused()

    def recover(self, crash):
        m_op, m_token = self.marker()
        report = None
        if self.variant == "runs": self.runs_check(m_op)
        L = self.log[-1]["op"] if self.log else 0
        at = next((e for e in self.log if e["op"] == m_op and e["kind"] != "S"), None)
        if m_op > L or (m_op > 0 and at is None):
            report = "hole"
        elif at is not None and at["token"] != m_token:
            raise Refused()
        w = next((i for i, e in enumerate(self.log)
                  if e["kind"] in ("D", "C") and e["op"] > m_op), None)
        if w is not None:
            if crash: raise CrashInStart()      # the copy was written, nothing was cut
            del self.log[w:]
            report = report or "set aside"
        self.last_report = report
        L = self.log[-1]["op"] if self.log else 0
        self.op = max(L, m_op) + 1
        if self.variant == "runs":
            D = self.runs(); known = {tx["run"] for tx in D}
            # The log's runs the database does not know are its own
            # history's (checked above): it takes them.
            for e in self.log:
                if e["kind"] == "S" and e["run"] not in known:
                    self.db.append(dict(op=e["op"], kind="R", token=token(), run=e["run"],
                                        prev=e["prev"], epoch=self.epoch))
            D = self.runs()
            run = token(); prev = D[-1]["run"] if D else None
            if self.rng.random() < P["log_fails"]: self.log_off = True
            else: self.log.append(dict(op=self.op, kind="S", token=token(), run=run, prev=prev,
                                       epoch=self.epoch, completes=None, dispatches=[]))
            if crash and w is None: raise CrashInStart()   # the entry is written, the row is not
            self.db.append(dict(op=self.op, kind="R", token=token(), run=run, prev=prev,
                                epoch=self.epoch))
            self.op += 1
        for e in self.log:
            if e["kind"] in ("C", "X"):
                self.pending.pop(e["completes"], None)
                self.resolved[e["completes"]] = e["token"] if e["kind"] == "C" else None
            for did in e.get("dispatches", ()): self.pending[did] = ["pending", e["token"]]

    def check_after_start(self):
        for did, tok in self.resolved.items():
            if tok is not None and not self.in_db(tok): raise Violation("G2")
        logged = {e["token"] for e in self.log}
        for tx in self.db:
            if tx["kind"] in ("D", "C") and tx["token"] not in logged and tx["token"] not in self.lost_reported:
                if self.last_report != "hole": raise Violation("G3")
                self.lost_reported.add(tx["token"])

def copies(w, rng, order):
    # A pair of copies. "stopped": both at one moment. Otherwise the
    # server runs on between the first copy and the second.
    if order == "stopped": return list(w.db), list(w.log)
    if order == "db first":
        db = list(w.db); w.run(rng.randint(1, 12)); return db, list(w.log)
    log = list(w.log); w.run(rng.randint(1, 12)); return list(w.db), log

def parted(w):
    # Whether the two files are of histories that parted, as far as
    # workers go: the log holds, at or under the marker, a worker entry
    # the database does not have; or the database has a worker
    # transaction where the log has another entry of that number.
    m_op, _ = w.marker()
    if any(e["kind"] in ("D", "C") and e["op"] <= m_op and not w.in_db(e["token"]) for e in w.log):
        return True
    at = {e["op"]: e["token"] for e in w.log if e["kind"] != "S"}
    return any(tx["kind"] in ("D", "C") and at.get(tx["op"], tx["token"]) != tx["token"] for tx in w.db)

def one_history(w):
    # The truth, from the epochs: both files are of one epoch, or the
    # older file is a part of what the newer one's epoch began with.
    if not w.db or not w.log: return True
    d, l = w.db[-1]["epoch"], w.log[-1]["epoch"]
    if d == l: return True
    def under(old, new, which, tip):
        # `new` descends from `old`, and the file that ends at `tip`
        # is a part of what `new` began with.
        e = new
        while e is not None and e != old: e = epochs[e]["parent"]
        return e is not None and tip in epochs[new][which]
    return under(d, l, "db", w.db[-1]["token"]) or under(l, d, "log", w.log[-1]["token"])

def schedule(seed, variant, family):
    # Returns (what the files started on were, what the start did).
    rng = random.Random(seed)
    w = World(rng, variant); w.start(); w.run(40)
    try:
        if family in ("stopped", "db first", "log first"):
            db, log = copies(w, rng, family); w.run(30)
            w.db, w.log = db, log
        elif family == "database only":
            db, _ = copies(w, rng, "stopped"); w.run(30); w.db = db
        elif family == "log only":
            _, log = copies(w, rng, "stopped"); w.run(30); w.log = log
        else:
            db, log = copies(w, rng, "stopped")
            other = World(rng, variant, db, log)
            other.lost_reported = set(w.lost_reported); other.epoch = w.epoch
            other.start()
            w.run(rng.randint(0, 25)); other.run(rng.randint(0, 25))
            if family == "other's database": w.db = list(other.db)
            else: w.log = list(other.log)
    except Refused:
        return "(before the files were put back)", "refused"
    except Violation as v:
        return "(before the files were put back)", str(v)
    if one_history(w):
        if parted(w): raise AssertionError(f"model: one history, yet parted (seed {seed})")
        kind = "one history"
    else:
        kind = "parted, a worker's work in question" if parted(w) else \
               "parted, no worker's work in question"
    try:
        w.start(); w.run(40)
    except Refused: return kind, "refused"
    except Violation as v: return kind, str(v)
    return kind, "started, nothing wrong"

families = ("stopped", "db first", "log first", "database only", "log only",
            "other's database", "other's log")
if __name__ == "__main__":
    seeds = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
    for variant in ("as built", "runs"):
        print(f"\n== {variant}: {seeds} schedules per case")
        for family in families:
            table = {}
            for seed in range(seeds):
                kind, outcome = schedule(seed, variant, family)
                table.setdefault(kind, {}).setdefault(outcome, 0)
                table[kind][outcome] += 1
            print(f"  put back: {family}")
            for kind in sorted(table):
                row = ", ".join(f"{k}={v}" for k, v in sorted(table[kind].items()))
                print(f"    {kind}: {row}")
