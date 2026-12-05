# A model of the log, the database and recovery with a selective marker.
#
# What is modelled as given (the assumptions the result rests on):
#   A1  Transactions are serial; a log entry is appended only after its
#       SQL succeeded and before COMMIT; a COMMIT that fails stops the
#       process.
#   A2  The database keeps a prefix of its commits: after a machine
#       failure it may have lost its last commits, never one in the
#       middle. (SQLite's journal; synchronous=NORMAL.)
#   A3  The log keeps a prefix of its entries, verified by its hash
#       chain; an unwritable log stays unwritten until restart, its
#       entries keep their numbers.
#   A4  The marker row is written in the same transaction as the entry
#       it names, for entries that dispatch or complete a worker.
#
# Checked, at every step of every schedule:
#   G1  A worker runs only for a dispatch whose transaction is in the
#       database at that moment.
#   G2  The server never holds a dispatch as completed whose
#       completion's writes are not in the database (and that is not
#       recorded dead).
#   G3  A worker transaction that is in the database and missing from
#       the log is reported at the next start.
import random, sys

class Violation(Exception): pass

class World:
    def __init__(self, rng, variant):
        self.rng = rng; self.variant = variant
        self.token = 0          # stands for an entry's checksum
        self.db = []            # committed transactions, in order: dicts
        self.log = []           # entries: dicts (op, kind, ...)
        self.aside = []         # entries recovery set aside
        self.log_off = False
        self.op = 1
        self.pending = {}       # dispatch id -> 'pending' | 'running'
        self.resolved = set()   # ids the server holds as completed or dead
        self.effects = {}       # dispatch id -> times the worker ran
        self.reports = []       # what recovery reported
        self.lost_reported = set()
        self.history = "A"      # which deployment's files these are
        self.foreign = False
        self.orphan_effects = 0 # workers that had run for a transaction the database then lost

    # ---- the database as it is
    def marker(self):
        for tx in reversed(self.db):
            if tx["kind"] in ("D", "C"): return (tx["op"], tx["token"])
        return (0, None)
    def db_has_dispatch(self, did):
        return any(tx["kind"] in ("D", "C") and did in tx["dispatches"] for tx in self.db)
    def db_has_completion(self, did):
        return any(tx["kind"] == "C" and tx["completes"] == did for tx in self.db)

    # ---- one mutation: SQL ok -> log -> COMMIT -> memory
    def mutate(self, kind, completes=None, crash=None):
        self.token += 1
        op = self.op
        n = self.rng.choice((1, 1, 2)) if kind == "D" else (self.rng.choice((0, 0, 1)) if kind == "C" else 0)
        entry = dict(op=op, kind=kind, token=(self.history, self.token), completes=completes,
                     dispatches=[(op, i) for i in range(n)])
        if not self.log_off:
            if self.rng.random() < P["log_fails"]: self.log_off = True
            else: self.log.append(entry)
        self.op += 1
        if crash == "before_commit": return self.process_crash()
        if self.rng.random() < P["commit_fails"]: return self.process_crash()   # A1
        self.db.append(entry)
        if crash == "after_commit": return self.process_crash()
        if kind == "C":
            self.pending.pop(completes, None); self.resolved.add(completes)
        for did in entry["dispatches"]: self.pending[did] = "pending"

    def dead(self, did):
        if not self.log_off: self.log.append(dict(op=self.op, kind="X", token=(self.history, 0), completes=did, dispatches=[]))
        self.op += 1
        self.pending.pop(did, None); self.resolved.add(did)

    def worker_step(self):
        ids = [d for d, s in self.pending.items() if s == "pending"]
        if ids:
            did = self.rng.choice(ids)
            if not self.db_has_dispatch(did):
                raise Violation(f"G1: worker {did} runs, its transaction is not in the database")
            self.effects[did] = self.effects.get(did, 0) + 1
            self.pending[did] = "running"
            return
        ids = [d for d, s in self.pending.items() if s == "running"]
        if ids:
            did = self.rng.choice(ids)
            r = self.rng.random()
            if r < 0.08: self.dead(did)
            else: self.mutate("C", completes=did, crash=self.rng.choice((None,) * 12 + ("before_commit", "after_commit")))

    # ---- failures
    def process_crash(self):
        self.restart()
    def machine_failure(self):
        cut = self.rng.randint(max(0, len(self.db) - 6), len(self.db)); del self.db[cut:]      # A2
        cut = self.rng.randint(max(0, len(self.log) - 6), len(self.log)); del self.log[cut:]   # A3
        self.restart()
    def restore_backup(self):
        cut = self.rng.randint(0, len(self.db)); del self.db[cut:]
        self.restart()
    def foreign_log(self):
        # The log of another deployment, with entries at the same numbers.
        self.log = [dict(e, token=("B", e["token"][1])) for e in self.log]
        self.foreign = True
        self.restart()

    def restart(self):
        self.pending = {}; self.resolved = set(); self.log_off = False
        crashes = 0
        while True:
            try:
                self.recover(crash_budget=[self.rng.random() < 0.3 and crashes < 3]); break
            except CrashInRecovery: crashes += 1
        self.check_after_recovery()

    # ---- recovery (the algorithm under test)
    def recover(self, crash_budget):
        v = self.variant
        L = self.log[-1]["op"] if self.log else 0
        m_op, m_token = self.marker() if v != "today" else (0, None)
        report = None
        if v != "today":
            at = next((e for e in self.log if e["op"] == m_op), None)
            if m_op > L or (m_op > 0 and at is None):
                report = "hole"          # the database committed a worker entry the log does not hold
            elif at is not None and at["token"] != m_token:
                if not self.foreign: raise Violation("G4: refused to start on files of one history")
                self.reports.append("mismatch"); raise Refused()
            # The decision is made permanent before anything else:
            # the log's worker entries the database does not have, and
            # all that follows the first of them (A2), are set aside.
            if v == "marker+setaside":
                w = next((i for i, e in enumerate(self.log) if e["kind"] in ("D", "C") and e["op"] > m_op), None)
                if w is not None:
                    if crash_budget[0]:
                        crash_budget[0] = False
                        # crash between copying aside and truncating: nothing changed
                        raise CrashInRecovery()
                    for e in self.log[w:]:
                        self.orphan_effects += sum(1 for d in e["dispatches"] if self.effects.pop(d, 0))
                    self.aside.extend(self.log[w:]); del self.log[w:]
                    report = report or "set aside"
        self.reports.append(report)
        self.last_report = report
        L = self.log[-1]["op"] if self.log else 0
        self.op = max(L, m_op, self.op if v == "today" else 0) + 1 if v != "today" else L + 1
        for e in self.log:
            if v == "marker-only" and e["kind"] in ("D", "C") and e["op"] > m_op: continue
            if e["kind"] in ("C", "X"):
                self.pending.pop(e["completes"], None); self.resolved.add(e["completes"])
            for did in e["dispatches"]: self.pending[did] = "pending"

    def check_after_recovery(self):
        for did in self.resolved:
            in_log_dead = any(e["kind"] == "X" and e["completes"] == did for e in self.log)
            if not in_log_dead and not self.db_has_completion(did):
                raise Violation(f"G2: {did} is held as completed; its completion is not in the database")
        logged = {e["op"] for e in self.log}
        for tx in self.db:
            if tx["kind"] in ("D", "C") and tx["op"] not in logged and tx["op"] not in self.lost_reported:
                if self.variant != "today" and self.last_report != "hole":
                    raise Violation(f"G3: worker transaction {tx['op']} is in the database, not in the log, and was not reported")
                self.lost_reported.add(tx["op"])

class CrashInRecovery(Exception): pass
class Refused(Exception): pass

P = dict(log_fails=0.004, commit_fails=0.01)

def schedule(seed, variant, steps=120):
    rng = random.Random(seed); w = World(rng, variant)
    try:
        for _ in range(steps):
            r = rng.random()
            if r < 0.30: w.mutate("P", crash=rng.choice((None,) * 30 + ("before_commit", "after_commit")))
            elif r < 0.50: w.mutate("D", crash=rng.choice((None,) * 12 + ("before_commit", "after_commit")))
            elif r < 0.92: w.worker_step()
            elif r < 0.95: w.process_crash()
            elif r < 0.98: w.machine_failure()
            elif r < 0.995: w.restore_backup()
            else: w.foreign_log()
    except Refused:
        return "refused", w
    return "ok", w

def campaign(variant, seeds):
    counts = dict(ok=0, refused=0); first = {}
    reports = {}
    reruns = 0; orphans = 0; undetected_foreign = 0
    for seed in range(seeds):
        try:
            outcome, w = schedule(seed, variant)
            counts[outcome] += 1
            for r in w.reports: reports[r] = reports.get(r, 0) + 1
            reruns += sum(1 for n in w.effects.values() if n > 1)
            orphans += w.orphan_effects
            if w.foreign and outcome == "ok": undetected_foreign += 1
        except Violation as v:
            kind = str(v)[:2]
            if kind not in first: first[kind] = (seed, str(v))
            counts[kind] = counts.get(kind, 0) + 1
    return counts, first, reports, reruns, orphans, undetected_foreign

seeds = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
for variant, what in (("today", "no marker (as the server is)"),
                      ("marker-only", "marker; entries past it skipped, log left as it is"),
                      ("marker+setaside", "marker; the uncommitted worker tail set aside at startup")):
    counts, first, reports, reruns, orphans, undetected_foreign = campaign(variant, seeds)
    print(f"\n{what}: {seeds} schedules")
    print("  schedules ending:", ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))
    for kind, (seed, text) in sorted(first.items()): print(f"  first {kind} violation, seed {seed}: {text}")
    print("  recoveries reporting:", ", ".join(f"{k}={v}" for k, v in sorted(reports.items(), key=lambda kv: str(kv[0]))))
    print(f"  workers that ran more than once (expected under failure): {reruns}")
    print(f"  workers that had run for a transaction the database then lost: {orphans}")
    print(f"  schedules where another deployment's log was not recognised: {undetected_foreign}")
