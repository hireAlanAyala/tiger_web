# Rule H: the hand-off. Every interleaving of one slot, in each region.
#
# The rule: a slot's two areas are never written by one side while the other
# may read or write them. The server publishes an assignment once
# (`assignment = g`, a number never used twice), does not touch the request
# area again until the process has handed the slot back (`done = g`) or is
# confirmed gone (reaped), and only then reclaims (`assignment = 0`). Inside a
# worker's run the two sides take turns: the process hands over with
# `turn = g + k` (its k-th QUERY) and the server with `reply = g + k`. A
# cancellation is one word (`cancel = g`); it revokes nothing.
# (In the request region's code below the assignment word is called `frame`.)
#
# As in rule_t_model.py: each step is one load or one store of one shared
# word, the scheduler runs any actor that can move, and the test is on the
# whole graph (dead = the server can no longer finish). Sequentially
# consistent: what carries it over to weak memory is checked beside this file
# (the litmus tests under herd7, ruleh.c under ThreadSanitizer).
#
# Schemes:
#   H             the rule as written
#   H-novalidate  a process does not load `frame` again after `owner`
#   H-revoke      the server reclaims at a cancellation, without waiting
#   H-wrap        assignment numbers wrap at `top` instead of never repeating
# The last three are controls: each must fail, to show the model can.
#
# What the model takes care over:
#
# - The kill and the reap are modelled as they happen. A kill is a signal
#   SENT (`sig_X = 1`); the process dies at some later step (`dead_X`), and
#   runs until then. The supervisor reaps its own CHILD, the group's leader
#   (`lead_X`), and tells the server so (`reaped_X`); as it reaps it sends the
#   group a kill (`Process.reap_try`, supervisor.zig). `child` says what the
#   process that maps the region is:
#     'direct'   the supervisor's child itself (clause P9: READY is refused
#                for a peer whose pid is not the child's). The leader's
#                death IS the mapping process's death.
#     'wrapper'  a descendant of the child (sh, npx, node, as on main). The
#                leader and the mapping process die at separate steps, and
#                either can die alone. A control: it must fail.
# - A process that reads a frame it cannot accept (a length, CRC or tag that
#   is wrong) finishes with nothing, `done` and all, as the rule says; it does
#   not go back to polling without `done`.
# - Two loads in one step, in the worker region: the server loads `done` and
#   `turn` together, a waiting worker `cancel` and `reply` together. That is
#   sound because each predicate is stable while the other side holds the
#   turn: only the worker stores `done` and `turn`, and it stores neither
#   while it waits; only the server stores `reply`, and `cancel` goes one way.
import sys
from rule_t_model import explore

def once(flag, need=None, unless=None):
    def f(s, l):
        if s[flag] or (need and not s[need]) or (unless and unless(s)): return False
        s[flag] = 1; return True
    return f

# ---------------------------------------------------------------- how a process ends
def add_process_end(actors, locals0, X, wrapper, unless=None):
    """The actors that end process X and tell the server.
    dead_X: the process that maps the region has stopped (it executes nothing).
    lead_X: the supervisor's child has exited. sig_X: a SIGKILL was sent to the
    group. reaped_X: the supervisor reaped its child and told the server."""
    dead, lead, sig, reaped = 'dead_' + X, 'lead_' + X, 'sig_' + X, 'reaped_' + X
    def mapper_ends(s, l):                       # on its own, at any step; or by a signal that was sent
        if s[dead] or (unless and unless(s) and not s[sig]): return False
        s[dead] = 1
        if not wrapper: s[lead] = 1              # P9: it is the child
        return True
    def leader_ends(s, l):                       # the wrapper, on its own or by the signal
        if s[lead] or (unless and unless(s) and not s[sig]): return False
        s[lead] = 1; return True
    def reap(s, l):                              # Process.reap_try: the child has exited; kill the group; waitpid
        if s[reaped] or not s[lead]: return False
        s[reaped] = 1; s[sig] = 1; return True
    actors['end_' + X] = mapper_ends; locals0['end_' + X] = {}
    if wrapper: actors['end_leader_' + X] = leader_ends; locals0['end_leader_' + X] = {}
    actors['reap_' + X] = reap; locals0['reap_' + X] = {}

# ---------------------------------------------------------------- request region
def request_region(scheme, plan, abandon=False, crash=False, top=None, child='direct'):
    """plan: who each frame is for, in order, e.g. 'QQ', 'QR', 'QRQ'."""
    validate = scheme != 'H-novalidate'
    revoke = scheme == 'H-revoke'
    S0 = dict(frame=0, owner=None, b1=0, b2=0, rlen=0, rcrc=0, a1=0, a2=0, alen=0, acrc=0, done=0, cancel=0,
              closed=0, timeout=0, sig_Q=0, lead_Q=0, dead_Q=0, reaped_Q=0, pubf=0, late=0, torn=0)
    wrapper = child == 'wrapper'
    def server(s, l):
        pc, fid = l['pc'], l['fid']; who = plan[fid - 1]
        gone = who == 'Q' and s['reaped_Q']
        def kill():
            if crash and who == 'Q' and s['timeout'] and not s['sig_Q']: s['sig_Q'] = 1; return True   # the kill is sent
            return False
        if pc == 'p0': assert s['frame'] == 0; s['b1'] = fid; l['pc'] = 'p1'
        elif pc == 'p1': s['b2'] = fid; l['pc'] = 'p2'
        elif pc == 'p2': s['rlen'] = 1; l['pc'] = 'p3'
        elif pc == 'p3': s['rcrc'] = fid; l['pc'] = 'p4'
        elif pc == 'p4': s['owner'] = who; l['pc'] = 'p5'
        elif pc == 'p5':                                                            # publish: one store, last
            l['num'] = 1 if (top and l['num'] == top) else l['num'] + 1
            s['frame'] = l['num']; l['g'] = l['num']; s['pubf'] = fid; l['pc'] = 'a0'
        elif pc == 'a0':
            if s['done'] == l['g']: l['pc'] = 'a1'
            elif fid == 1 and abandon and s['closed']: l['pc'] = 'c0'
            elif gone: l['pc'] = 'x0'
            else: return kill()
        elif pc == 'a1': l['n'] = s['alen']; l['pc'] = 'a2'
        elif pc == 'a2': l['c'] = s['acrc']; l['pc'] = 'a3'
        elif pc == 'a3': l['y'] = s['a1']; l['pc'] = 'a4'
        elif pc == 'a4':
            if l['n'] == 1 and l['y'] == s['a2'] == l['c'] == fid: l['acc'] += (fid,)
            elif l['n'] != 0: l['refused'] += (fid,)                                # a finished answer that is not whole
            l['pc'] = 'x0'
        elif pc == 'c0': s['cancel'] = l['g']; l['pc'] = 'x0' if revoke else 'c1'   # abandon: say so, then wait
        elif pc == 'c1':
            if s['done'] == l['g'] or gone: l['pc'] = 'x0'
            else: return kill()
        elif pc == 'x0':                                                            # reclaim: one store
            s['frame'] = 0; s['pubf'] = 0
            if fid < len(plan): l['fid'] = fid + 1; l['pc'] = 'p0'
            else: l['pc'] = 'end'
        else: return False
        return True
    def reader(me):
        def put(s, l, k, v):
            s[k] = v
            if s['pubf'] != l['x1']: s['late'] = 1                                  # a store for a frame the slot no longer holds
        def f(s, l):
            if s.get('dead_' + me): return False
            pc = l['pc']
            if pc == 'r0':
                v = s['frame']
                if v == 0 or v == l['seen']: return False
                l['s'] = v; l['pc'] = 'r1'
            elif pc == 'r1': l['o'] = s['owner']; l['pc'] = 'r2'
            elif pc == 'r2':
                if validate and s['frame'] != l['s']: l['pc'] = 'r0'               # moved: look again
                else:
                    l['seen'] = l['s']
                    l['pc'] = 'r3' if l['o'] == me else 'r0'
            elif pc == 'r3': l['c'] = s['rcrc']; l['pc'] = 'r4'
            elif pc == 'r4': l['x1'] = s['b1']; l['pc'] = 'r5'
            elif pc == 'r5': l['x2'] = s['b2']; l['pc'] = 'r6'
            elif pc == 'r6':
                if not (l['x1'] == l['x2'] == l['c']): s['torn'] = 1; l['pc'] = 'e0'               # unreadable: finish with nothing
                elif s['cancel'] == l['s']: l['pc'] = 'e0'                          # cancelled before it ran
                else: l['runs'] += (l['x1'],); l['pc'] = 'r7'
            elif pc == 'r7': put(s, l, 'a1', l['x1']); l['pc'] = 'r8'
            elif pc == 'r8': put(s, l, 'a2', l['x1']); l['pc'] = 'r9'
            elif pc == 'r9': put(s, l, 'alen', 1); l['pc'] = 'r10'
            elif pc == 'r10': put(s, l, 'acrc', l['x1']); l['pc'] = 'r11'
            elif pc == 'r11': put(s, l, 'done', l['s']); l['pc'] = 'r0'             # the hand-back: one store, last
            elif pc == 'e0': put(s, l, 'alen', 0); l['pc'] = 'e1'
            elif pc == 'e1': put(s, l, 'done', l['s']); l['pc'] = 'r0'
            return True
        return f
    R0 = dict(pc='r0', seen=0, s=0, o=None, c=0, x1=0, x2=0, runs=())
    actors = {'S': server}; locals0 = {'S': dict(pc='p0', fid=1, num=0, g=0, n=0, c=0, y=0, acc=(), refused=())}
    for p in sorted(set(plan)): actors[p] = reader(p); locals0[p] = dict(R0)
    if abandon: actors['close'] = once('closed'); locals0['close'] = {}
    if crash:
        actors['timeout'] = once('timeout'); locals0['timeout'] = {}
        add_process_end(actors, locals0, 'Q', wrapper)
    names, states, can, nsucc = explore(S0, actors, locals0, lambda s, L: L['S']['pc'] == 'end')
    res = dict(states=len(states), dead=0, deadlock=0, twice=0, wrong=0, torn=0, late=0, refused=0)
    for i, (s, ls) in enumerate(states):
        L = dict(zip(names, ls))
        runs = sum((L[p]['runs'] for p in set(plan)), ())
        if len(runs) != len(set(runs)): res['twice'] += 1
        if any(plan[f - 1] != p for p in set(plan) for f in L[p]['runs']): res['wrong'] += 1
        if s['torn']: res['torn'] += 1
        if s['late']: res['late'] += 1
        if L['S']['refused']: res['refused'] += 1
        if not can[i]:
            res['dead'] += 1
            if nsucc[i] == 0: res['deadlock'] += 1
    return res

# ---------------------------------------------------------------- worker region
def worker_region(scheme, queries, kill, same, child='direct'):
    """Run 1 for W with `queries` queries (the server answers one and cuts the
    run short at a second), stopped at any moment or not; then run 2 on the
    same slot, for W again (`same`, when W is not gone) or for W2."""
    revoke = scheme == 'H-revoke'
    # Assignment numbers are multiples of 8 here (128 in the server), so that
    # g + k names the k-th exchange of assignment g and nothing else, ever.
    # The slot was used before: assignment 8 was stopped after one query. Its
    # words still stand: turn 9, reply 9, done 8, cancel 8.
    S0 = dict(frame=0, owner=None, rk=None, body=None, alen=0, acrc=None, turn=9, reply=9, done=8, cancel=8,
              deadline=0, grace=0, sig_W=0, lead_W=0, dead_W=0, reaped_W=0, gen=1, late=0, bad=0)
    wrapper = child == 'wrapper'
    def server(s, l):
        pc = l['pc']
        def kill_or_wait():
            if kill and s['grace'] and not s['sig_W']: s['sig_W'] = 1; return True       # the kill is sent
            return False
        if pc == 'p0': assert s['frame'] == 0; s['rk'] = ('call', 1); l['pc'] = 'p1'
        elif pc == 'p1': s['owner'] = 'W'; l['pc'] = 'p2'
        elif pc == 'p2': l['num'] += 8; s['frame'] = l['g'] = l['num']; l['pc'] = 'l0'
        elif pc == 'l0':                                                            # in flight: is it finished?
            if s['reaped_W']: l['pc'] = 'x0'
            elif s['deadline']: l['pc'] = 's0'
            elif s['done'] == l['g']: l['pc'] = 'd1'
            elif s['turn'] == l['g'] + l['asked'] + 1: l['pc'] = 'l1'               # limit: `done` and `turn` in one step
            else: return False
        elif pc == 'l1': l['len'] = s['alen']; l['pc'] = 'l2'
        elif pc == 'l2': l['c'] = s['acrc']; l['pc'] = 'l3'
        elif pc == 'l3':
            y = s['body']
            if not (l['len'] == 1 and y is not None and y == l['c'] and y[0] == 'query' and y[1] == 1):
                s['bad'] = 1; l['pc'] = 's0'                                        # a turn handed back with no whole QUERY
            elif y[2] != l['asked']: s['bad'] = 1; l['pc'] = 's0'
            elif l['asked'] < 1: l['asked'] += 1; l['qid'] = y[2]; l['pc'] = 'q0'
            else: l['pc'] = 's0'                                                    # queries_too_many
        elif pc == 'q0': s['rk'] = ('qr', 1, l['qid']); l['pc'] = 'q1'               # the server has the turn
        elif pc == 'q1': s['reply'] = l['g'] + l['asked']; l['pc'] = 'l0'               # the turn goes back: one store, last
        elif pc == 'd1': l['len'] = s['alen']; l['pc'] = 'd2'
        elif pc == 'd2': l['c'] = s['acrc']; l['pc'] = 'd3'
        elif pc == 'd3':
            if l['len'] == 1 and s['body'] == l['c'] == ('result', 1): l['acc'] += (1,)
            l['pc'] = 'x0'
        elif pc == 's0': s['cancel'] = l['g']; l['pc'] = 'x0' if revoke else 's1'     # stop: one store
        elif pc == 's1':                                                            # stopping: finished, or gone
            if s['done'] == l['g'] or s['reaped_W']: l['pc'] = 'x0'
            else: return kill_or_wait()
        elif pc == 'x0': s['frame'] = 0; s['gen'] = 2; l['pc'] = 'g0'                 # reclaim
        elif pc == 'g0': s['rk'] = ('call', 2); l['pc'] = 'g1'
        elif pc == 'g1':
            # W again only if W is whole: not ended, not asked to end. (A run given
            # to a process that then ends is the server's "process ended" road.)
            l['second'] = 'W' if (same and not (s['dead_W'] or s['lead_W'] or s['sig_W'] or s['reaped_W'])) else 'W2'
            s['owner'] = l['second']; l['pc'] = 'g2'
        elif pc == 'g2': l['num'] += 8; s['frame'] = l['g'] = l['num']; l['pc'] = 'm0'
        elif pc == 'm0':
            if s['done'] == l['g']: l['pc'] = 'm1'
            else: return False
        elif pc == 'm1': l['len'] = s['alen']; l['pc'] = 'm2'
        elif pc == 'm2': l['c'] = s['acrc']; l['pc'] = 'm3'
        elif pc == 'm3':
            if l['len'] == 1 and s['body'] == l['c'] == ('result', 2): l['acc'] += (2,); l['pc'] = 'end'
            else: s['bad'] = 1; l['pc'] = 'stuck'                                     # run 2's answer was spoiled
        else: return False
        return True
    def worker(me):
        def put(s, l, k, v):
            s[k] = v
            if s['gen'] != l['r']: s['late'] = 1                                    # a store for a run the slot no longer holds
        def f(s, l):
            if s.get('dead_' + me): return False
            pc = l['pc']; nq = queries if l['r'] == 1 else 0
            if pc == 'w0':
                v = s['frame']
                if v == 0 or v == l['seen']: return False
                l['s'] = v; l['pc'] = 'w1'
            elif pc == 'w1': l['o'] = s['owner']; l['pc'] = 'w2'
            elif pc == 'w2':
                if s['frame'] != l['s']: l['pc'] = 'w0'
                else:
                    l['seen'] = l['s']
                    if l['o'] == me: l['g'] = l['s']; l['pc'] = 'w3'
                    else: l['pc'] = 'w0'
            elif pc == 'w3':
                c = s['rk']
                if c is None or c[0] != 'call': s['bad'] = 1; l['pc'] = 'e0'               # unreadable: finish with nothing
                else: l['r'] = c[1]; l['k'] = 0; l['pc'] = 'w4'
            elif pc == 'w4':
                if s['cancel'] == l['g']: l['pc'] = 'e0'                             # stopped before it ran
                else: l['runs'] += (l['r'],); l['pc'] = 'qa' if (queries if l['r'] == 1 else 0) else 'r1'
            elif pc == 'qa': l['pc'] = 'e0' if s['cancel'] == l['g'] else 'q1'        # db.query: refused once stopped
            elif pc == 'q1': put(s, l, 'body', ('query', l['r'], l['k'])); l['pc'] = 'q2'
            elif pc == 'q2': put(s, l, 'alen', 1); l['pc'] = 'q3'
            elif pc == 'q3': put(s, l, 'acrc', ('query', l['r'], l['k'])); l['pc'] = 'q4'
            elif pc == 'q4': put(s, l, 'turn', l['g'] + l['k'] + 1); l['pc'] = 'q5'   # the turn goes to the server: one store, last
            elif pc == 'q5':                                                        # limit: `cancel` and `reply` in one step
                if s['cancel'] == l['g']: l['pc'] = 'e0'
                elif s['reply'] == l['g'] + l['k'] + 1: l['pc'] = 'q6'
                else: return False
            elif pc == 'q6': l['c'] = s['rk']; l['pc'] = 'q7'
            elif pc == 'q7':
                if l['c'] == ('qr', l['r'], l['k']): l['k'] += 1; l['pc'] = 'qa' if l['k'] < nq else 'r1'
                else: s['bad'] = 1; l['pc'] = 'e0'
            elif pc == 'r1': put(s, l, 'body', ('result', l['r'])); l['pc'] = 'r2'
            elif pc == 'r2': put(s, l, 'alen', 1); l['pc'] = 'r3'
            elif pc == 'r3': put(s, l, 'acrc', ('result', l['r'])); l['pc'] = 'r4'
            elif pc == 'r4': put(s, l, 'done', l['g']); l['pc'] = 'w0'               # finished: one store, last
            elif pc == 'e0': put(s, l, 'alen', 0); l['pc'] = 'e1'                    # finished with nothing
            elif pc == 'e1': put(s, l, 'done', l['g']); l['pc'] = 'w0'
            return True
        return f
    W0 = dict(pc='w0', seen=0, s=0, o=None, g=0, c=None, r=0, runs=(), k=0)
    actors = {'S': server, 'W': worker('W'), 'W2': worker('W2'), 'deadline': once('deadline')}
    locals0 = {'S': dict(pc='p0', num=8, g=0, len=0, c=None, asked=0, qid=0, second=None, acc=()),
               'W': dict(W0), 'W2': dict(W0), 'deadline': {}}
    if kill:
        actors['grace'] = once('grace', 'deadline'); locals0['grace'] = {}
        # W may die at any step of run 1. (Run 2's own loss is the server's
        # ordinary "process ended" road and is not modelled.)
        add_process_end(actors, locals0, 'W', wrapper, unless=lambda s: s['gen'] == 2)
    names, states, can, nsucc = explore(S0, actors, locals0, lambda s, L: L['S']['pc'] == 'end')
    res = dict(states=len(states), dead=0, deadlock=0, twice=0, late=0, bad=0, never_took=0)
    for i, (s, ls) in enumerate(states):
        L = dict(zip(names, ls))
        runs = L['W']['runs'] + L['W2']['runs']
        if len(runs) != len(set(runs)) or 1 in L['W2']['runs']: res['twice'] += 1
        if s['late']: res['late'] += 1
        if s['bad']: res['bad'] += 1
        if not can[i]:
            res['dead'] += 1
            if nsucc[i] == 0: res['deadlock'] += 1
            if 1 not in L['W']['runs']: res['never_took'] += 1
    return res

if __name__ == '__main__':
    print('rule H, request region')
    rows = [('N answered, M at once, same process', 'QQ', {}),
            ('N abandoned at any step, M to the same process', 'QQ', dict(abandon=True)),
            ('N abandoned at any step, M to another process', 'QR', dict(abandon=True)),
            ('the same, and Q may die or be killed at any step', 'QR', dict(abandon=True, crash=True)),
            ('three frames, Q R Q, each answered', 'QRQ', {})]
    for title, plan, kw in rows:
        for scheme in ['H', 'H-novalidate', 'H-revoke']:
            if scheme == 'H-revoke' and not kw.get('abandon'): continue
            r = request_region(scheme, plan, **kw)
            print(f"  {title:50s} {scheme:13s} states={r['states']:7d} twice={r['twice']} wrong_process={r['wrong']} "
                  f"torn={r['torn']} late_store={r['late']} refused={r['refused']} dead={r['dead']} deadlock={r['deadlock']}")
    for top in [2, 3]:
        r = request_region('H-wrap', 'QRQ', top=top)
        print(f"  {'three frames, Q R Q, numbers wrap at ' + str(top):50s} {'H-wrap':13s} states={r['states']:7d} twice={r['twice']} "
              f"wrong_process={r['wrong']} torn={r['torn']} late_store={r['late']} refused={r['refused']} dead={r['dead']} deadlock={r['deadlock']}")
    print('rule H, request region, what the reaped process is (N abandoned at any step, M to another process, Q may die or be killed)')
    for child in ['direct', 'wrapper']:
        r = request_region('H', 'QR', abandon=True, crash=True, child=child)
        print(f"  child={child:8s} states={r['states']:7d} twice={r['twice']} wrong_process={r['wrong']} torn={r['torn']} "
              f"late_store={r['late']} refused={r['refused']} dead={r['dead']} deadlock={r['deadlock']}")
    print('rule H, worker region, what the reaped process is (run 2 to W2, kill and reap)')
    for child in ['direct', 'wrapper']:
        for queries in [0, 1, 2]:
            r = worker_region('H', queries, True, False, child=child)
            print(f"  child={child:8s} queries={queries} states={r['states']:7d} twice={r['twice']} late_store={r['late']} "
                  f"spoiled={r['bad']} dead={r['dead']} deadlock={r['deadlock']}")
    print('rule H, worker region: run 1 for W (stopped at any moment, or not), then run 2 on the same slot')
    for same in [False, True]:
        for kill in [True, False]:
            for queries in [0, 1, 2]:
                for scheme in ['H', 'H-revoke']:
                    r = worker_region(scheme, queries, kill, same)
                    print(f"  run 2 to {'W again' if same else 'W2     '} kill_and_reap={'yes' if kill else 'no ':3s} queries={queries} {scheme:9s} "
                          f"states={r['states']:7d} twice={r['twice']} late_store={r['late']} spoiled={r['bad']} dead={r['dead']} "
                          f"deadlock={r['deadlock']} (W never ran run 1: {r['never_took']})")
