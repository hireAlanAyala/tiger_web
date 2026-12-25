# Rule T, the protocol rule H was weighed against: every interleaving of one slot, in each region.
#
# Each actor step is one load, one store or one compare-and-swap of one shared
# word; the scheduler may run any actor that is not blocked. Sequentially
# consistent: this checks the protocol's logic, not the barriers.
#
# Readers and the server loop for ever, so a final state is not the test.
# The test is on the whole graph of reachable states:
#   dead      a state from which the server can no longer finish (it is
#             stuck, or it looks again for ever): "ran, answer never taken"
#   deadlock  the part of dead in which no actor can move at all
#   twice     a CALL ran more than once
#   late      a process stored into a slot after the server gave the slot to
#             the next run (worker region: the slot must be held until then)
#
# Schemes: rev3 is rule T's third draft; rev4-nodefer and rev4-noclaim
# each leave one part of the fourth out, to show which part carries what; rev4 adds the claim on `owner`
# (bit 63, by compare-and-swap), the deferred withdrawal, the odd
# `sidecar_seq` of the empty answer, `seen = s` on every way out of a poll,
# and a refused copy looked at again only when the answer's header changed.
#
# For the comparison with rule H (handoff_model.py); the
# defaults leave every earlier line of output as it was:
#   request_region(plan=, top=, track=)  a third frame; a sequence number that
#       wraps at `top` (odd; the next even number is then 2); `stale`, a
#       store for a frame the slot no longer holds
#   worker_region(same=)                 run 2 goes to W again, if W is alive
import sys
from collections import deque

def explore(S0, actors, locals0, goal):
    skeys = list(S0); names = list(actors)
    lkeys = [list(locals0[n]) for n in names]
    def freeze(s, ls): return (tuple(s[k] for k in skeys), tuple(tuple(l[k] for k in lkeys[i]) for i, l in enumerate(ls)))
    def thaw(key): return dict(zip(skeys, key[0])), [dict(zip(lkeys[i], t)) for i, t in enumerate(key[1])]
    init = freeze(S0, [locals0[n] for n in names])
    ids = {init: 0}; keys = [init]; preds = [[]]; nsucc = [0]; queue = deque([0])
    while queue:
        i = queue.popleft()
        s, ls = thaw(keys[i])
        for a, n in enumerate(names):
            s2 = dict(s); l2 = dict(ls[a])
            if not actors[n](s2, l2): continue
            ls2 = list(ls); ls2[a] = l2
            k = freeze(s2, ls2)
            j = ids.get(k)
            if j is None:
                j = len(keys); ids[k] = j; keys.append(k); preds.append([]); nsucc.append(0); queue.append(j)
            preds[j].append(i); nsucc[i] += 1
    states = [thaw(k) for k in keys]
    good = [goal(s, dict(zip(names, ls))) for s, ls in states]
    can = list(good); queue = deque(i for i, g in enumerate(good) if g)
    while queue:
        j = queue.popleft()
        for i in preds[j]:
            if not can[i]: can[i] = True; queue.append(i)
    return names, states, can, nsucc

OWNER = lambda o: o[0] if o else None

# ---------------------------------------------------------------- request region
def request_region(scheme, scenario, plan=None, top=None, track=False):
    cas = scheme.startswith('rev4')
    defer = scheme == 'rev4'             # 'rev4-nodefer': the claim, but a withdrawal that does not wait for it
    second = 'R' if scenario.startswith('reuse') else 'Q'
    crash = scenario.endswith('crash')
    S0 = dict(seq=0, owner=None, b1=0, b2=0, rlen=0, rcrc=0, a1=0, a2=0, alen=0, acrc=0, sseq=0,
              closed=0, dead_Q=0, reaped_Q=0)
    if track: S0.update(pubf=0, stale=0)
    if plan is None: plan = 'Q' + second
    def server(s, l):
        pc, fid, who = l['pc'], l['fid'], l['who']
        if pc == 'p0': assert s['seq'] % 2 == 0; s['seq'] += 1; l['pc'] = 'p1'      # T1: odd
        elif pc == 'p1': s['b1'] = fid; l['pc'] = 'p2'
        elif pc == 'p2': s['b2'] = fid; l['pc'] = 'p3'
        elif pc == 'p3': s['rlen'] = 1; l['pc'] = 'p4'
        elif pc == 'p4': s['rcrc'] = fid; l['pc'] = 'p5'
        elif pc == 'p5': s['owner'] = (who, 0); l['pc'] = 'p6'
        elif pc == 'p6':                                                             # T3: even
            s['seq'] = 2 if (top and s['seq'] == top) else s['seq'] + 1; l['cur'] = s['seq']; l['pc'] = 'a0'
            if track: s['pubf'] = fid
        elif pc == 'a0':
            if fid == 1 and (s['closed'] or s['reaped_Q']): l['pc'] = 'w0'           # give N up
            elif s['sseq'] == l['cur']: l['q'] = s['sseq']; l['pc'] = 'a1'
            else: return False
        elif pc == 'a1': l['n'] = s['alen']; l['pc'] = 'a2'
        elif pc == 'a2': l['c'] = s['acrc']; l['pc'] = 'a3'
        elif pc == 'a3': l['y'] = s['a1']; l['pc'] = 'a4'
        elif pc == 'a4':
            if l['n'] == 1 and l['y'] == s['a2'] == l['c'] == fid:
                l['acc'] += (fid,); l['pc'] = 'f0'
            elif cas: l['snap'] = (l['q'], l['n'], l['c']); l['pc'] = 'a5'           # refused: wait for a change
            else: l['pc'] = 'a0'                                                     # rev3: copy again each tick
        elif pc == 'a5':
            if fid == 1 and (s['closed'] or s['reaped_Q']): l['pc'] = 'w0'
            elif (s['sseq'], s['alen'], s['acrc']) != l['snap']: l['pc'] = 'a0'
            else: return False
        elif pc == 'f0': s['owner'] = None; l['pc'] = 'f1'                           # answered: plain store
        elif pc == 'w0':                                                             # withdraw
            if not defer: s['owner'] = None; l['pc'] = 'f1'
            elif s['owner'] == (who, 0): s['owner'] = None; l['pc'] = 'f1'           # CAS who -> 0
            elif s['reaped_' + who]: s['owner'] = None; l['pc'] = 'f1'               # the writer is gone
            else: return False                                                       # draining: look again
        elif pc == 'f1':
            s['rcrc'] = 0
            if track: s['pubf'] = 0
            if fid < len(plan): l['fid'] = fid + 1; l['who'] = plan[fid]; l['pc'] = 'p0'
            else: l['pc'] = 'done'
        else: return False
        return True
    def reader(me):
        def mark(s, l):
            if track and s['pubf'] != l['x1']: s['stale'] = 1
        def f(s, l):
            if s.get('dead_' + me): return False
            pc = l['pc']
            if pc == 'r0':
                v = s['seq']
                if v == 0 or v % 2 or v == l['seen']: return False
                l['s'] = v; l['pc'] = 'r1'
                if cas: l['seen'] = v                                                # every way out sets seen
            elif pc == 'r1':
                if OWNER(s['owner']) != me: l['seen'] = l['s']; l['pc'] = 'r0'
                else: l['pc'] = 'r2'
            elif pc == 'r2':
                l['c'] = s['rcrc']
                l['pc'] = 'r0' if (l['c'] == 0 or s['rlen'] != 1) else 'r3'
            elif pc == 'r3': l['x1'] = s['b1']; l['pc'] = 'r4'
            elif pc == 'r4': l['x2'] = s['b2']; l['pc'] = 'r5'
            elif pc == 'r5': l['pc'] = 'r6' if s['seq'] == l['s'] else 'r0'         # after the fence
            elif pc == 'r6':
                l['pc'] = 'r0'
                if OWNER(s['owner']) != me: l['seen'] = l['s']
                elif not (l['x1'] == l['x2'] == l['c']): l['seen'] = l['s']
                else:
                    l['seen'] = l['s']
                    if l['x1'] == l['ran']: l['guard'] = 1
                    else: l['ran'] = l['x1']; l['runs'] += (l['x1'],); l['pc'] = 'r7'
            elif pc == 'r7':                                                         # step 5 begins
                if cas:
                    if s['owner'] == (me, 0): s['owner'] = (me, 1); l['pc'] = 'r8'   # CAS me -> me|W
                    else: l['pc'] = 'r0'
                else: l['pc'] = 'r8' if OWNER(s['owner']) == me else 'r0'
            elif pc == 'r8': s['a1'] = l['x1']; l['pc'] = 'r9'; mark(s, l)
            elif pc == 'r9': s['a2'] = l['x1']; l['pc'] = 'r10'; mark(s, l)
            elif pc == 'r10': s['alen'] = 1; l['pc'] = 'r11'; mark(s, l)
            elif pc == 'r11': s['acrc'] = l['x1']; l['pc'] = 'r12'; mark(s, l)
            elif pc == 'r12': s['sseq'] = l['s']; l['pc'] = 'r13' if cas else 'r0'; mark(s, l)
            elif pc == 'r13':
                if s['owner'] == (me, 1): s['owner'] = (me, 0)                       # CAS me|W -> me
                l['pc'] = 'r0'
            return True
        return f
    def once(flag, need=None):
        def f(s, l):
            if s[flag] or (need and not s[need]): return False
            s[flag] = 1; return True
        return f
    R0 = dict(pc='r0', seen=0, s=0, c=0, x1=0, x2=0, ran=0, runs=(), guard=0)
    actors = {'S': server, 'Q': reader('Q')}
    locals0 = {'S': dict(pc='p0', fid=1, who='Q', cur=0, q=0, n=0, c=0, y=0, snap=None, acc=()), 'Q': dict(R0)}
    if 'R' in plan: actors['R'] = reader('R'); locals0['R'] = dict(R0)
    if scenario != 'answer_then_next': actors['close'] = once('closed'); locals0['close'] = {}
    if crash:
        actors['crash_Q'] = once('dead_Q'); locals0['crash_Q'] = {}
        actors['reap_Q'] = once('reaped_Q', 'dead_Q'); locals0['reap_Q'] = {}
    names, states, can, nsucc = explore(S0, actors, locals0, lambda s, L: L['S']['pc'] == 'done')
    res = dict(states=len(states), dead=0, deadlock=0, twice=0, guard=0, mixed=0, stale=0)
    for i, (s, ls) in enumerate(states):
        L = dict(zip(names, ls))
        runs = L['Q']['runs'] + (L['R']['runs'] if 'R' in L else ())
        if len(runs) != len(set(runs)): res['twice'] += 1
        if L['Q']['guard'] or ('R' in L and L['R']['guard']): res['guard'] += 1
        if track and s['stale']: res['stale'] += 1
        if not can[i]:
            res['dead'] += 1
            if nsucc[i] == 0: res['deadlock'] += 1
    return res

# ---------------------------------------------------------------- worker region
def worker_region(scheme, queries, kill, same=False):
    odd = scheme.startswith('rev4')      # the empty answer's odd number, and the settle rule that reads it
    cas = scheme == 'rev4'               # 'rev4-noclaim': the odd marker without the claim on `owner`
    # seq 2 and sidecar_seq 3: an earlier run on this slot was stopped at 2 and
    # settled with the odd 3, so a stale odd number stands when this run starts.
    S0 = dict(seq=2, owner=None, rk=None, body=None, alen=0, acrc=None, sseq=3 if odd else 2,
              deadline=0, grace=0, dead_W=0, reaped_W=0, gen=1, late=0, bad=0)
    def server(s, l):
        pc, cur = l['pc'], l['cur']
        def kill_or_wait():
            if kill and s['grace'] and not s['dead_W']: s['dead_W'] = 1; return True  # the grace passed: kill
            return False
        if pc == 'p0': s['seq'] += 1; l['pc'] = 'p1'
        elif pc == 'p1': s['rk'] = ('call', 1); l['pc'] = 'p2'
        elif pc == 'p2': s['owner'] = ('W', 0); l['pc'] = 'p3'
        elif pc == 'p3': s['seq'] += 1; l['cur'] = s['seq']; l['pc'] = 'l0'
        elif pc == 'l0':                                                              # in flight
            if s['reaped_W']: l['pc'] = 'g0'
            elif s['deadline']: l['pc'] = 's0'
            elif s['sseq'] == cur: l['q'] = cur; l['pc'] = 'l1'
            else: return False
        elif pc == 'l1': l['n'] = s['alen']; l['pc'] = 'l2'
        elif pc == 'l2': l['c'] = s['acrc']; l['pc'] = 'l3'
        elif pc == 'l3':
            y = s['body']
            valid = l['n'] == 1 and y is not None and l['c'] == y
            if valid and y == ('result', 1): l['acc'] += (1,); l['pc'] = 'c0'
            elif valid and y[0] == 'query' and y[1] == 1:
                if l['answered'] < 1: l['answered'] += 1; l['qid'] = y[2]; l['pc'] = 'q0'
                else: l['pc'] = 's0'                                                  # queries_too_many
            else: l['snap'] = (l['q'], l['n'], l['c']); l['pc'] = 'l5'
        elif pc == 'l5':
            if s['reaped_W'] or s['deadline'] or (s['sseq'], s['alen'], s['acrc']) != l['snap']: l['pc'] = 'l0'
            else: return False
        elif pc == 'q0': s['seq'] += 1; l['pc'] = 'q1'                                # QUERY_RESULT: a publish
        elif pc == 'q1': s['rk'] = ('qr', 1, l['qid']); l['pc'] = 'q2'
        elif pc == 'q2': s['seq'] += 1; l['cur'] = s['seq']; l['pc'] = 'l0'
        elif pc == 'c0': s['owner'] = None; l['pc'] = 'g0'                            # answered: plain store
        elif pc == 's0':                                                              # stop
            if not cas: s['owner'] = None; l['pc'] = 's1'
            elif s['owner'] == ('W', 0): s['owner'] = None; l['pc'] = 's1'            # CAS W -> 0
            elif s['reaped_W']: s['owner'] = None; l['pc'] = 'g0'
            else: return kill_or_wait()                                               # W is writing: deferred
        elif pc == 's1':                                                              # stop_answered
            q = s['sseq']
            if s['reaped_W']: l['pc'] = 'g0'
            elif odd and q == (cur + 1) & 0xFFFFFFFF: l['pc'] = 'g0'                  # the odd marker: settled
            elif q == cur and l['snap'] != (q, s['alen'], s['acrc']): l['q'] = q; l['pc'] = 's2'
            else: return kill_or_wait()
        elif pc == 's2':
            l['n'] = s['alen']
            l['pc'] = 'g0' if (not odd and l['n'] == 0) else 's3'                     # rev3 settles on length 0
        elif pc == 's3': l['c'] = s['acrc']; l['pc'] = 's4'
        elif pc == 's4':
            y = s['body']
            if l['n'] == 1 and y == ('result', 1) and l['c'] == y: l['pc'] = 'g0'     # a RESULT of this run
            else: l['snap'] = (l['q'], l['n'], l['c']); l['pc'] = 's1'
        elif pc == 'g0': s['gen'] = 2; s['seq'] += 1; l['snap'] = None; l['pc'] = 'g1'  # the slot goes to W2
        elif pc == 'g1': s['rk'] = ('call', 2); l['pc'] = 'g2'
        elif pc == 'g2': s['owner'] = ('W' if (same and not s['dead_W']) else 'W2', 0); l['pc'] = 'g3'
        elif pc == 'g3': s['seq'] += 1; l['cur'] = s['seq']; l['pc'] = 'm0'
        elif pc == 'm0':
            if s['sseq'] == cur and l['snap'] != (cur, s['alen'], s['acrc']): l['q'] = cur; l['pc'] = 'm1'
            else: return False
        elif pc == 'm1': l['n'] = s['alen']; l['pc'] = 'm2'
        elif pc == 'm2': l['c'] = s['acrc']; l['pc'] = 'm3'
        elif pc == 'm3':
            y = s['body']
            if l['n'] == 1 and y == ('result', 2) and l['c'] == y: l['acc'] += (2,); l['pc'] = 'done'
            else: l['snap'] = (l['q'], l['n'], l['c']); l['pc'] = 'm0'
        else: return False
        return True
    def worker(me, rid0, nq0):
        run = [0]
        def put(s, k, v):
            s[k] = v
            if s['gen'] == 2 and (run[0] == 1 if same else me == 'W'): s['late'] = 1
        def claim(s, l, nxt):
            if cas:
                if s['owner'] == (me, 0): put(s, 'owner', (me, 1)); l['pc'] = nxt
                else: l['pc'] = 'e0'
            else: l['pc'] = nxt if OWNER(s['owner']) == me else 'e0'
        def unclaim(s):
            if cas and s['owner'] == (me, 1): put(s, 'owner', (me, 0))
        def f(s, l):
            if s.get('dead_' + me): return False
            pc = l['pc']
            rid = l['ran'] if same else rid0; nq = (nq0 if rid == 1 else 0) if same else nq0; run[0] = rid
            if pc == 'w0':
                v = s['seq']
                if v == 0 or v % 2 or v == l['seen']: return False
                l['s'] = v; l['seen'] = v; l['pc'] = 'w1'
            elif pc == 'w1': l['pc'] = 'w2' if OWNER(s['owner']) == me else 'w0'
            elif pc == 'w2': l['c'] = s['rk']; l['pc'] = 'w3'
            elif pc == 'w3': l['pc'] = 'w4' if s['seq'] == l['s'] else 'w0'
            elif pc == 'w4':
                l['pc'] = 'w0'
                if OWNER(s['owner']) == me and l['c'][0] == 'call' and l['c'][1] != l['ran']:
                    l['ran'] = l['c'][1]; l['runs'] += (l['c'][1],); l['k'] = 0
                    if same: nq = nq0 if l['ran'] == 1 else 0
                    l['pc'] = 'qa' if nq else 'ra'
            elif pc == 'qa': claim(s, l, 'q1')
            elif pc == 'q1': put(s, 'body', ('query', rid, l['k'])); l['pc'] = 'q2'
            elif pc == 'q2': put(s, 'alen', 1); l['pc'] = 'q3'
            elif pc == 'q3': put(s, 'acrc', ('query', rid, l['k'])); l['pc'] = 'q4'
            elif pc == 'q4': put(s, 'sseq', l['s']); l['pc'] = 'q5'
            elif pc == 'q5': unclaim(s); l['pc'] = 'q6'
            elif pc == 'q6':                                                          # wait for the QUERY_RESULT
                if OWNER(s['owner']) != me: l['pc'] = 'e0'
                elif s['seq'] % 2 == 0 and s['seq'] != l['s']: l['s2'] = s['seq']; l['pc'] = 'q7'
                else: return False
            elif pc == 'q7': l['c'] = s['rk']; l['pc'] = 'q8'
            elif pc == 'q8': l['pc'] = 'q9' if s['seq'] == l['s2'] else 'q6'
            elif pc == 'q9':
                if OWNER(s['owner']) != me: l['pc'] = 'e0'
                elif l['c'] == ('qr', rid, l['k']):
                    l['s'] = l['s2']; l['seen'] = l['s2']; l['k'] += 1
                    l['pc'] = 'qa' if l['k'] < nq else 'ra'
                else: s['bad'] = 1; l['pc'] = 'e0'
            elif pc == 'ra': claim(s, l, 'r1')
            elif pc == 'r1': put(s, 'body', ('result', rid)); l['pc'] = 'r2'
            elif pc == 'r2': put(s, 'alen', 1); l['pc'] = 'r3'
            elif pc == 'r3': put(s, 'acrc', ('result', rid)); l['pc'] = 'r4'
            elif pc == 'r4': put(s, 'sseq', l['s']); l['pc'] = 'r5'
            elif pc == 'r5': unclaim(s); l['pc'] = 'w0'
            elif pc == 'e0': put(s, 'alen', 0); l['pc'] = 'e1'                        # the empty answer
            elif pc == 'e1': put(s, 'acrc', ('empty',)); l['pc'] = 'e2'
            elif pc == 'e2':
                v = s['seq']
                if odd and v % 2: s['bad'] = 1
                put(s, 'sseq', (v + 1) & 0xFFFFFFFF if odd else v); l['pc'] = 'w0'
            return True
        return f
    def once(flag, need=None):
        def f(s, l):
            if s[flag] or (need and not s[need]): return False
            s[flag] = 1; return True
        return f
    W0 = dict(pc='w0', seen=2, s=0, s2=0, c=None, ran=0, runs=(), k=0)
    actors = {'S': server, 'W': worker('W', 1, queries), 'W2': worker('W2', 2, 0), 'deadline': once('deadline')}
    locals0 = {'S': dict(pc='p0', cur=2, q=0, n=0, c=None, snap=None, answered=0, qid=0, acc=()),
               'W': dict(W0), 'W2': dict(W0), 'deadline': {}}
    if kill:
        actors['grace'] = once('grace', 'deadline'); locals0['grace'] = {}
        actors['crash_W'] = (lambda s, l: s['gen'] != 2 and once('dead_W')(s, l)) if same else once('dead_W'); locals0['crash_W'] = {}
        actors['reap_W'] = once('reaped_W', 'dead_W'); locals0['reap_W'] = {}
    names, states, can, nsucc = explore(S0, actors, locals0, lambda s, L: L['S']['pc'] == 'done')
    res = dict(states=len(states), dead=0, deadlock=0, dead_W_ran=0, dead_W_never_took=0, twice=0, late=0, bad=0)
    for i, (s, ls) in enumerate(states):
        L = dict(zip(names, ls))
        runs = L['W']['runs'] + L['W2']['runs']
        if len(runs) != len(set(runs)) or (2 in L['W']['runs'] and not same) or 1 in L['W2']['runs']: res['twice'] += 1
        if s['late']: res['late'] += 1
        if s['bad']: res['bad'] += 1
        if not can[i]:
            res['dead'] += 1
            if nsucc[i] == 0: res['deadlock'] += 1
            if 1 in L['W']['runs']: res['dead_W_ran'] += 1
            else: res['dead_W_never_took'] += 1
    return res

if __name__ == '__main__':
    print('request region: N for Q, then M on the same slot')
    for scenario in ['answer_then_next', 'withdraw_then_next', 'reuse_other', 'reuse_other_crash']:
        for scheme in ['rev3', 'rev4-nodefer', 'rev4']:
            r = request_region(scheme, scenario)
            print(f"  {scenario:19s} {scheme:12s} states={r['states']:7d} twice={r['twice']} guard_fired={r['guard']} "
                  f"dead={r['dead']} deadlock={r['deadlock']}")
    print('worker region: run 1 for W (stopped at any moment, or not), then run 2 for W2 on the same slot')
    for kill in [True, False]:
        for queries in [0, 1, 2]:
            for scheme in ['rev3', 'rev4-noclaim', 'rev4']:
                r = worker_region(scheme, queries, kill)
                print(f"  kill_and_reap={'yes' if kill else 'no ':3s} queries={queries} {scheme:12s} states={r['states']:7d} "
                      f"twice={r['twice']} late_store={r['late']} odd_seen_by_empty={r['bad']} dead={r['dead']} "
                      f"deadlock={r['deadlock']} (W ran: {r['dead_W_ran']}, W never took the CALL: {r['dead_W_never_took']})")
    if '--compare' in sys.argv:
        print('for the comparison with rule H (scheme rev4)')
        for title, scenario, kw in [
                ('N given up at any step, M to the same process: stores for N after M was published', 'withdraw_then_next', dict(track=True)),
                ('N given up at any step, M to another process: the same count', 'reuse_other', dict(track=True)),
                ('three frames Q R Q, each answered, no wrap', 'answer_then_next', dict(plan='QRQ')),
                ('three frames Q R Q, the number wraps at 5 (N and the third frame are both 2)', 'answer_then_next', dict(plan='QRQ', top=5)),
                ('three frames Q R Q, the number wraps at 7', 'answer_then_next', dict(plan='QRQ', top=7))]:
            r = request_region('rev4', scenario, **kw)
            print(f"  {title}: states={r['states']} twice={r['twice']} guard_fired={r['guard']} stale_store={r['stale']} "
                  f"dead={r['dead']} deadlock={r['deadlock']}")
        for kill in [True, False]:
            for queries in [0, 1, 2]:
                r = worker_region('rev4', queries, kill, same=True)
                print(f"  worker region, run 2 to W again: kill_and_reap={'yes' if kill else 'no ':3s} queries={queries} states={r['states']:7d} "
                      f"twice={r['twice']} late_store={r['late']} odd_seen_by_empty={r['bad']} dead={r['dead']} deadlock={r['deadlock']} "
                      f"(W ran: {r['dead_W_ran']}, W never took the CALL: {r['dead_W_never_took']})")
