// The native poll's hand-off (shm_handoff.h), the very functions shm.c
// calls, on threads: a server thread that publishes, cancels at random,
// reads on `done` and reclaims, as src/framework/shm_bus.zig does, and
// two process threads that take and finish with `handoff_take` and
// `handoff_finish`. The six words are atomics; the lengths, CRCs and
// both areas plain memory, so that ThreadSanitizer reports any access to
// them that the words do not order: the hand-off's happens-before
// argument, checked on every execution it sees.
//
// Build and run (src/scripts/handoff_checks.sh):
//   cc -O1 -g -fsanitize=thread -pthread -I packages/ts/native
//     packages/ts/native/test/handoff_tsan.c -o handoff_tsan && ./handoff_tsan 20000
// Exit 0 with "bad=0 twice=0", and no ThreadSanitizer report.
//
// Two controls, each built from this file, break the rule and must be
// seen to fail in the one way each can:
//   -DCONTROL_REVOKE        the server reclaims a slot at its
//                           cancellation, without waiting for `done`: a
//                           process then finishes a slot taken from it,
//                           and handoff_finish's check stops it (abort,
//                           "a slot taken from this process"). The
//                           control of that check.
//   -DCONTROL_RELAXED_DONE  the server loads `done` relaxed: nothing
//                           orders the process's answer before the
//                           server's read of it, and ThreadSanitizer
//                           must report the race. No process is wronged,
//                           so nothing else can fail: the control of the
//                           race check.
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>

#include "shm_handoff.h"

enum { FRAME = 4096, SLOTS = 2, PROCESSES = 2 };

static uint8_t memory[SLOTS][HANDOFF_BLOCK_SIZE + 2 * FRAME] __attribute__((aligned(64)));
static atomic_int stop;
// Per request id: how many times a process ran it. Request ids are 1
// to the number of rounds.
static atomic_uchar *runs;
static long runs_count;

static handoff_slot slot_of(int index) {
  handoff_slot slot = {
    .header = memory[index],
    .request = memory[index] + HANDOFF_BLOCK_SIZE,
    .response = memory[index] + HANDOFF_BLOCK_SIZE + FRAME,
    .frame_max = FRAME,
  };
  return slot;
}

static uint64_t rng(uint64_t *s) {
  *s ^= *s << 13;
  *s ^= *s >> 7;
  *s ^= *s << 17;
  return *s;
}

static void *process(void *arg) {
  uint64_t id = (uint64_t)(uintptr_t)arg;
  handoff_holder holders[SLOTS] = {{0, 0, 0, 0, 0}};
  static __thread uint8_t copy[FRAME];
  static __thread uint8_t answer[FRAME];
  while (!atomic_load(&stop)) {
    int ran = 0;
    for (int i = 0; i < SLOTS; i++) {
      handoff_slot slot = slot_of(i);
      uint32_t len = 0;
      uint64_t a = 0;
      if (handoff_take(&slot, &holders[i], id, copy, &len, &a) != HANDOFF_CALL) continue;
      // The answer: the CALL's request id, and its args echoed.
      // Built in the process's own memory: the finish checks the slot
      // is still its own before it copies it in.
      uint32_t args = len - HANDOFF_CALL_HEADER;
      answer[0] = 0x11;
      memcpy(answer + 1, copy + 1, 8);
      answer[9] = 0;
      memcpy(answer + 10, copy + HANDOFF_CALL_HEADER, args);
      uint64_t request_id = handoff_request_id(copy);
      if (request_id == 0 || (long)request_id > runs_count) abort();
      atomic_fetch_add(&runs[request_id], 1);
      handoff_finish_held(&slot, &holders[i], a, id, answer, 10 + args);
      ran = 1;
    }
    if (!ran) sched_yield();
  }
  return NULL;
}

int main(int argc, char **argv) {
  long rounds = argc > 1 ? atol(argv[1]) : 20000;
  handoff_crc_self_test();
  runs_count = rounds;
  runs = calloc((size_t)rounds + 1, sizeof(*runs));
  if (runs == NULL) abort();
  pthread_t threads[PROCESSES];
  for (uintptr_t p = 0; p < PROCESSES; p++) pthread_create(&threads[p], NULL, process, (void *)(p + 1));

  uint64_t seed = 0x9e3779b97f4a7c15ull;
  uint64_t next = 128;
  uint64_t assignments[SLOTS] = {0};
  uint64_t request_ids[SLOTS] = {0};
  int cancelled[SLOTS] = {0};
  long published = 0, answered = 0, abandoned = 0, bad = 0, nothing = 0;
  uint64_t request_id = 1;
  while (answered + abandoned < rounds) {
    for (int i = 0; i < SLOTS; i++) {
      handoff_slot slot = slot_of(i);
      if (assignments[i] == 0) {
        if (published >= rounds) continue;
        // Publish: the frame, its length and CRC (plain), owner, then
        // the assignment.
        uint32_t args = (uint32_t)(rng(&seed) % 200);
        uint8_t *request = (uint8_t *)slot.request;
        request[0] = HANDOFF_TAG_CALL;
        for (int b = 0; b < 8; b++) request[1 + b] = (uint8_t)(request_id >> (56 - 8 * b));
        request[9] = 0;
        request[10] = 0;
        for (uint32_t b = 0; b < args; b++) request[HANDOFF_CALL_HEADER + b] = (uint8_t)(request_id + b);
        uint32_t len = HANDOFF_CALL_HEADER + args;
        uint32_t crc = handoff_crc_frame(request, len);
        memcpy(slot.header + HANDOFF_REQUEST_LEN, &len, 4);
        memcpy(slot.header + HANDOFF_REQUEST_CRC, &crc, 4);
        handoff_store(slot.header, HANDOFF_OWNER, 1 + rng(&seed) % PROCESSES);
        handoff_store(slot.header, HANDOFF_ASSIGNMENT, next);
        assignments[i] = next;
        request_ids[i] = request_id;
        cancelled[i] = 0;
        next += 128;
        request_id += 1;
        published += 1;
        continue;
      }
      // Give up at random: cancel = g; the slot stays the process's.
      if (!cancelled[i] && rng(&seed) % 256 == 0) {
        handoff_store(slot.header, HANDOFF_CANCEL, assignments[i]);
        cancelled[i] = 1;
#ifdef CONTROL_REVOKE
        abandoned += 1;
        handoff_store(slot.header, HANDOFF_ASSIGNMENT, 0);
        assignments[i] = 0;
        continue;
#endif
      }
#ifdef CONTROL_RELAXED_DONE
      uint64_t done = __atomic_load_n((const uint64_t *)(slot.header + HANDOFF_DONE), __ATOMIC_RELAXED);
#else
      uint64_t done = handoff_load(slot.header, HANDOFF_DONE);
#endif
      if (done != assignments[i]) continue;
      if (cancelled[i]) {
        abandoned += 1; // nothing is read
      } else {
        uint32_t len, crc;
        memcpy(&len, slot.header + HANDOFF_RESPONSE_LEN, 4);
        memcpy(&crc, slot.header + HANDOFF_RESPONSE_CRC, 4);
        uint8_t answer[FRAME];
        if (len == 0 || len > FRAME) {
          nothing += 1;
        } else {
          memcpy(answer, slot.response, len);
          uint64_t id = handoff_request_id(answer);
          if (handoff_crc_frame(answer, len) != crc || id != request_ids[i]) bad += 1;
          for (uint32_t b = 10; b < len; b++) {
            if (answer[b] != (uint8_t)(request_ids[i] + (b - 10))) {
              bad += 1;
              break;
            }
          }
        }
        answered += 1;
      }
      // Reclaim: one store.
      handoff_store(slot.header, HANDOFF_ASSIGNMENT, 0);
      assignments[i] = 0;
    }
  }
  atomic_store(&stop, 1);
  for (int p = 0; p < PROCESSES; p++) pthread_join(threads[p], NULL);
  // No request id runs twice.
  long ran = 0, twice = 0;
  for (long r = 1; r <= rounds; r++) {
    long count = atomic_load(&runs[r]);
    ran += count;
    if (count > 1) twice += 1;
  }
  free(runs);
  printf("handoff_tsan rounds=%ld published=%ld answered=%ld abandoned=%ld nothing=%ld ran=%ld "
         "twice=%ld bad=%ld\n", rounds, published, answered, abandoned, nothing, ran, twice, bad);
  return bad == 0 && twice == 0 && nothing == 0 ? 0 : 1;
}
