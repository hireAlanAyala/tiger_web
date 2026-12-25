// A control: ruleh.c with `done` stored relaxed, so that nothing orders the
// process's last plain accesses before the server's; ThreadSanitizer must
// report the race. Otherwise as ruleh.c: rule H as threads: one slot, a server, two process places
// (each respawned with a new id after it dies). Header words are C11 SeqCst
// atomics; lengths, CRCs and both areas are plain memory, so ThreadSanitizer
// checks the happens-before argument on every execution it sees.
// Modes: argv[1] = "H" (the rule), "revoke" (reclaim at cancel without
// waiting for done: a control that must fail), "worker" (runs with queries).
#define _GNU_SOURCE
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sched.h>

_Static_assert(__atomic_always_lock_free(8, 0), "u64 atomics must be lock-free across processes");
enum { AREA = 256, ROUNDS_DEFAULT = 20000, STRIDE = 128 };
struct slot {
  _Atomic uint64_t assignment, owner, cancel, reply, done, turn;
  uint32_t request_len, request_crc, response_len, response_crc;
  uint8_t request[AREA], response[AREA];
};
static struct slot S;
static int mode_revoke, mode_worker;
static _Atomic uint64_t runs_of[1 << 20]; // how many times assignment g/STRIDE ran
static _Atomic int bad;

static uint32_t crc(uint32_t len, const uint8_t *p) { uint32_t h = 2166136261u ^ len; for (uint32_t i = 0; i < len; i++) h = (h ^ p[i]) * 16777619u; return h | 1; }
static uint64_t rng(uint64_t *s) { *s ^= *s << 13; *s ^= *s >> 7; *s ^= *s << 17; return *s; }
static void fill(uint8_t *p, uint32_t len, uint64_t tag) { for (uint32_t i = 0; i < len; i++) p[i] = (uint8_t)(tag * 31 + i); }
static int check(const uint8_t *p, uint32_t len, uint64_t tag) { for (uint32_t i = 0; i < len; i++) if (p[i] != (uint8_t)(tag * 31 + i)) return 0; return 1; }

struct proc { uint64_t id; uint64_t seed; pthread_t t; int alive; };
static void maybe_die(struct proc *me, int where) { (void)where; if (rng(&me->seed) % 4000 == 0) pthread_exit(0); }

static void *process(void *arg) {
  struct proc *me = arg; uint64_t seen = 0; uint8_t copy[AREA];
  for (;;) {
    uint64_t a = atomic_load(&S.assignment);
    if (a == UINT64_MAX) return 0;                       // the harness's end
    if (a == 0 || a == seen) { sched_yield(); continue; }
    uint64_t o = atomic_load(&S.owner);
    if (atomic_load(&S.assignment) != a) continue;       // step 3
    seen = a;
    if (o != me->id) continue;
    maybe_die(me, 1);
    uint32_t len = S.request_len, c = S.request_crc;     // plain, step 5
    if (len > AREA) { atomic_fetch_add(&bad, 1); len = 0; }
    memcpy(copy, S.request, len);
    int whole = crc(len, copy) == c && check(copy, len, a);
    if (!whole) atomic_fetch_add(&bad, 1);
    maybe_die(me, 2);
    int stopped = atomic_load(&S.cancel) == a;
    if (!stopped && whole) {
      atomic_fetch_add(&runs_of[(a / STRIDE) % (1 << 20)], 1);
      if (mode_worker) {
        for (uint64_t k = 1; k <= 2 && !stopped; k++) {
          if (atomic_load(&S.cancel) == a) { stopped = 1; break; }
          uint32_t ql = 8 + (uint32_t)(rng(&me->seed) % 100);
          fill(S.response, ql, a + k); S.response_len = ql; S.response_crc = crc(ql, S.response);
          maybe_die(me, 3);
          atomic_store(&S.turn, a + k);
          for (;;) {
            if (atomic_load(&S.cancel) == a) { stopped = 1; break; }
            if (atomic_load(&S.reply) == a + k) {
              uint32_t rl = S.request_len, rc = S.request_crc;
              if (rl > AREA) { atomic_fetch_add(&bad, 1); break; }
              memcpy(copy, S.request, rl);
              if (crc(rl, copy) != rc || !check(copy, rl, a + k + 1000)) atomic_fetch_add(&bad, 1);
              break;
            }
            sched_yield();
          }
          maybe_die(me, 4);
        }
      }
    }
    if (!stopped && whole) {
      uint32_t al = 9 + (uint32_t)(rng(&me->seed) % (AREA - 9));
      fill(S.response, al, a); S.response_len = al;
      maybe_die(me, 5);
      S.response_crc = crc(al, S.response);
    } else {
      S.response_len = 0;
    }
    maybe_die(me, 6);
    atomic_store_explicit(&S.done, a, memory_order_relaxed);                           // last, once
  }
}

int main(int argc, char **argv) {
  mode_revoke = argc > 1 && !strcmp(argv[1], "revoke");
  mode_worker = argc > 1 && !strcmp(argv[1], "worker");
  int rounds = argc > 2 ? atoi(argv[2]) : ROUNDS_DEFAULT;
  struct proc P[2]; uint64_t seed = 88172645463325252ull, next_id = 1;
  for (int i = 0; i < 2; i++) { P[i] = (struct proc){ .id = next_id++, .seed = seed + i * 7919, .alive = 1 }; pthread_create(&P[i].t, 0, process, &P[i]); }
  uint64_t g = 0; long answered = 0, abandoned = 0, reaped = 0, failed = 0, queries = 0;
  for (int r = 0; r < rounds; r++) {
    int w = (int)(rng(&seed) % 2);
    g += STRIDE;
    uint32_t len = 9 + (uint32_t)(rng(&seed) % (AREA - 9));
    fill(S.request, len, g); S.request_len = len; S.request_crc = crc(len, S.request);
    atomic_store(&S.owner, P[w].id);
    atomic_store(&S.assignment, g);                     // the publish
    int is_abandoned = 0; uint64_t asked = 0; long spins = 0; long give_up_at = (long)(rng(&seed) % 3000);
    int cancel_now = rng(&seed) % 3 == 0;
    for (;;) {
      if (atomic_load(&S.done) == g) {
        if (!is_abandoned) {
          uint32_t al = S.response_len, ac = S.response_crc; uint8_t copy[AREA];
          if (al == 0) failed++;
          else if (al > AREA) atomic_fetch_add(&bad, 1);
          else { memcpy(copy, S.response, al); if (crc(al, copy) != ac || !check(copy, al, g)) atomic_fetch_add(&bad, 1); else answered++; }
        }
        break;
      }
      if (mode_worker && !is_abandoned && atomic_load(&S.turn) == g + asked + 1) {
        uint32_t ql = S.response_len, qc = S.response_crc; uint8_t copy[AREA];
        if (ql > AREA) { atomic_fetch_add(&bad, 1); ql = 0; }
        memcpy(copy, S.response, ql);
        if (crc(ql, copy) != qc || !check(copy, ql, g + asked + 1)) atomic_fetch_add(&bad, 1);
        asked++; queries++;
        uint32_t rl = 9 + (uint32_t)(rng(&seed) % (AREA - 9));
        fill(S.request, rl, g + asked + 1000); S.request_len = rl; S.request_crc = crc(rl, S.request);
        atomic_store(&S.reply, g + asked);
      }
      if (!is_abandoned && cancel_now && spins >= give_up_at) {
        atomic_store(&S.cancel, g); is_abandoned = 1; abandoned++;
        if (mode_revoke) break;                         // the control: reclaim without waiting
      }
      if (pthread_tryjoin_np(P[w].t, 0) == 0) {         // reaped: the process is gone
        reaped++;
        P[w] = (struct proc){ .id = next_id++, .seed = rng(&seed), .alive = 1 };
        pthread_create(&P[w].t, 0, process, &P[w]);
        break;
      }
      spins++; sched_yield();
    }
    atomic_store(&S.assignment, 0);                     // reclaim
  }
  atomic_store(&S.assignment, UINT64_MAX);
  for (int i = 0; i < 2; i++) pthread_join(P[i].t, 0);
  long twice = 0; for (int i = 0; i < (1 << 20); i++) if (atomic_load(&runs_of[i]) > 1) twice++;
  printf("%s rounds=%d answered=%ld failed_or_empty=%ld abandoned=%ld reaped=%ld queries=%ld twice=%ld bad=%d\n",
         argc > 1 ? argv[1] : "H", rounds, answered, failed, abandoned, reaped, queries, twice, atomic_load(&bad));
  return atomic_load(&bad) || twice ? 1 : 0;
}
