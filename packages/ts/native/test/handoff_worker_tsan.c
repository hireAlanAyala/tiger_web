// The native code's worker region (shm_handoff.h), the very functions
// shm.c calls for the TypeScript worker host, on threads: a server thread
// that publishes runs, answers each QUERY on its turn (`turn = g + k`,
// then `reply = g + k`), stops runs at random (`cancel = g`), reads on
// `done` and reclaims, as src/framework/worker_dispatch.zig does; and two
// worker process threads that take with `handoff_take`, ask with
// `handoff_query` and `handoff_reply_take`, and finish with
// `handoff_finish`, with nothing once stopped. The six words are atomics;
// the lengths, CRCs and both areas plain memory, so that
// ThreadSanitizer reports any access to them that the words do not
// order: the turns' happens-before argument, checked on every execution
// it sees.
//
// Build and run (src/scripts/handoff_checks.sh native):
//   cc -O1 -g -fsanitize=thread -pthread -I packages/ts/native
//     packages/ts/native/test/handoff_worker_tsan.c -o w && ./w 20000
// Exit 0 with "bad=0 twice=0", and no ThreadSanitizer report. Two
// counts make sure the runs it judges are the ones that matter: runs
// with queries that finish with a RESULT, every query answered
// (`answered_queries`, more than 0: a run whose queries could not be
// answered would end only by a stop, and look clean); and runs
// cancelled before their take (`cancel = g` stored before the publish,
// one in 16), none of which may be run (`precancelled`, more than 0,
// `precancelled_ran` 0).
//
// Two controls, each built from this file, break the rule and must be
// seen to fail in the one way each can:
//   -DCONTROL_REVOKE        the server reclaims a run's slot at its stop,
//                           without waiting for `done`, and gives it to
//                           another run: the process still in the first
//                           one then stores into a slot taken from it,
//                           and the native code's check stops it (abort,
//                           "taken from this process").
//   -DCONTROL_RELAXED_TURN  the server loads `turn` relaxed: nothing
//                           orders the process's QUERY before the
//                           server's read of it, and ThreadSanitizer must
//                           report the race.
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>

#include "shm_handoff.h"

enum { FRAME = 4096, SLOTS = 2, PROCESSES = 2, QUERIES_MAX = 3 };

static uint8_t memory[SLOTS][HANDOFF_BLOCK_SIZE + 2 * FRAME] __attribute__((aligned(64)));
static atomic_int stop;
static atomic_uchar *runs;
static long runs_count;
static atomic_long process_bad;
// The runs the server cancelled before it published them: never run.
static uint8_t *precancelled;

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

static void put_u64_be(uint8_t *at, uint64_t value) {
  for (int b = 0; b < 8; b++) at[b] = (uint8_t)(value >> (56 - 8 * b));
}

// The answer to query `query_id` of run `request_id`: a function of both.
static uint32_t rows_of(uint64_t request_id, uint16_t query_id) {
  return (uint32_t)(request_id * 131u + query_id);
}

static void *process(void *arg) {
  uint64_t id = (uint64_t)(uintptr_t)arg;
  handoff_holder holders[SLOTS] = {{0, 0, 0, 0, 0}};
  static __thread uint8_t copy[FRAME];
  uint8_t query[16];
  uint8_t result[16];
  while (!atomic_load(&stop)) {
    int ran = 0;
    for (int i = 0; i < SLOTS; i++) {
      handoff_slot slot = slot_of(i);
      uint32_t len = 0;
      uint64_t a = 0;
      if (handoff_take(&slot, &holders[i], id, copy, &len, &a) != HANDOFF_CALL) continue;
      ran = 1;
      uint64_t request_id = handoff_request_id(copy);
      if (request_id == 0 || (long)request_id > runs_count) abort();
      atomic_fetch_add(&runs[request_id], 1);
      int stopped = 0;
      uint16_t queries = (uint16_t)(request_id % (QUERIES_MAX + 1));
      for (uint16_t q = 0; q < queries && !stopped; q++) {
        // QUERY: [0x12][request_id][query_id]
        query[0] = 0x12;
        put_u64_be(query + 1, request_id);
        query[9] = (uint8_t)(q >> 8);
        query[10] = (uint8_t)q;
        handoff_stood stood = handoff_query(&slot, &holders[i], a, id, q + 1, query, 11);
        if (stood == HANDOFF_QUERY_REFUSED) abort();
        if (stood == HANDOFF_STOPPED) {
          stopped = 1;
          break;
        }
        uint32_t answer_len = 0;
        handoff_reply reply;
        while ((reply = handoff_reply_take(&slot, &holders[i], a, q + 1, request_id, q, copy,
                                           &answer_len)) == HANDOFF_WAITING) {
          sched_yield();
        }
        if (reply == HANDOFF_REPLY_REFUSED) abort();
        if (reply == HANDOFF_REPLY_STOPPED) {
          stopped = 1;
        } else if (reply == HANDOFF_BROKEN || answer_len != 15) {
          atomic_fetch_add(&process_bad, 1);
        } else {
          uint32_t rows;
          memcpy(&rows, copy + 11, 4);
          if (rows != rows_of(request_id, q)) atomic_fetch_add(&process_bad, 1);
        }
      }
      if (stopped || handoff_load(slot.header, HANDOFF_CANCEL) == a) {
        handoff_finish_held(&slot, &holders[i], a, id, NULL, 0);
        continue;
      }
      // RESULT: [0x11][request_id][0x00], in the process's own memory:
      // the finish checks the slot first, then copies it in.
      result[0] = 0x11;
      put_u64_be(result + 1, request_id);
      result[9] = 0;
      handoff_finish_held(&slot, &holders[i], a, id, result, 10);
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
  precancelled = calloc((size_t)rounds + 1, 1);
  if (runs == NULL || precancelled == NULL) abort();
  pthread_t threads[PROCESSES];
  for (uintptr_t p = 0; p < PROCESSES; p++) pthread_create(&threads[p], NULL, process, (void *)(p + 1));

  uint64_t seed = 0x2545f4914f6cdd1dull;
  uint64_t next = 128;
  uint64_t assignments[SLOTS] = {0}, request_ids[SLOTS] = {0}, owners[SLOTS] = {0};
  uint16_t answered_queries[SLOTS] = {0};
  int stopped[SLOTS] = {0};
  int busy[PROCESSES + 1] = {0};
  long published = 0, answered = 0, abandoned = 0, bad = 0, queries = 0;
  long answered_queries_runs = 0, precancelled_count = 0;
  uint64_t request_id = 1;
  while (answered + abandoned < rounds) {
    for (int i = 0; i < SLOTS; i++) {
      handoff_slot slot = slot_of(i);
      if (assignments[i] == 0) {
        if (published >= rounds) continue;
        // One run at a time per process.
        uint64_t owner = 1 + rng(&seed) % PROCESSES;
        if (busy[owner]) continue;
        uint8_t *request = (uint8_t *)slot.request;
        request[0] = HANDOFF_TAG_CALL;
        put_u64_be(request + 1, request_id);
        request[9] = 0;
        request[10] = 1;
        request[11] = 'w';
        uint32_t len = HANDOFF_CALL_HEADER + 1;
        uint32_t crc = handoff_crc_frame(request, len);
        memcpy(slot.header + HANDOFF_REQUEST_LEN, &len, 4);
        memcpy(slot.header + HANDOFF_REQUEST_CRC, &crc, 4);
        handoff_store(slot.header, HANDOFF_OWNER, owner);
        // One run in 16 is stopped before it is published: whenever its
        // process takes it, `cancel` already reads its number.
        int precancel = rng(&seed) % 16 == 0;
        if (precancel) {
          handoff_store(slot.header, HANDOFF_CANCEL, next);
          precancelled[request_id] = 1;
          precancelled_count += 1;
        }
        handoff_store(slot.header, HANDOFF_ASSIGNMENT, next);
        assignments[i] = next;
        request_ids[i] = request_id;
        owners[i] = owner;
        busy[owner] = 1;
        answered_queries[i] = 0;
        stopped[i] = precancel;
        next += HANDOFF_ASSIGNMENT_STEP;
        request_id += 1;
        published += 1;
        continue;
      }
      uint64_t g = assignments[i];
      // Stop at random: cancel = g; the slot stays the process's.
      if (!stopped[i] && rng(&seed) % 128 == 0) {
        handoff_store(slot.header, HANDOFF_CANCEL, g);
        stopped[i] = 1;
#ifdef CONTROL_REVOKE
        abandoned += 1;
        handoff_store(slot.header, HANDOFF_ASSIGNMENT, 0);
        assignments[i] = 0;
        busy[owners[i]] = 0;
        continue;
#endif
      }
      if (handoff_load(slot.header, HANDOFF_DONE) == g) {
        if (stopped[i]) {
          abandoned += 1; // nothing is read
        } else {
          uint32_t len, crc;
          memcpy(&len, slot.header + HANDOFF_RESPONSE_LEN, 4);
          memcpy(&crc, slot.header + HANDOFF_RESPONSE_CRC, 4);
          uint8_t answer[FRAME];
          // Every query of the run was answered before its RESULT.
          uint16_t expected = (uint16_t)(request_ids[i] % (QUERIES_MAX + 1));
          if (answered_queries[i] != expected) bad += 1;
          if (expected > 0) answered_queries_runs += 1;
          if (len != 10) {
            bad += 1;
          } else {
            memcpy(answer, slot.response, len);
            if (handoff_crc_frame(answer, len) != crc || answer[0] != 0x11 ||
                handoff_request_id(answer) != request_ids[i]) {
              bad += 1;
            }
          }
          answered += 1;
        }
        handoff_store(slot.header, HANDOFF_ASSIGNMENT, 0);
        assignments[i] = 0;
        busy[owners[i]] = 0;
        continue;
      }
      if (stopped[i]) continue;
      uint64_t k = (uint64_t)answered_queries[i] + 1;
#ifdef CONTROL_RELAXED_TURN
      uint64_t turn = __atomic_load_n((const uint64_t *)(slot.header + HANDOFF_TURN), __ATOMIC_RELAXED);
#else
      uint64_t turn = handoff_load(slot.header, HANDOFF_TURN);
#endif
      if (turn != g + k) continue;
      // The server's turn: the QUERY, copied and checked; its answer.
      uint32_t len, crc;
      memcpy(&len, slot.header + HANDOFF_RESPONSE_LEN, 4);
      memcpy(&crc, slot.header + HANDOFF_RESPONSE_CRC, 4);
      uint8_t query[FRAME];
      uint16_t query_id = 0;
      if (len != 11) {
        bad += 1;
      } else {
        memcpy(query, slot.response, len);
        query_id = (uint16_t)(((uint16_t)query[9] << 8) | query[10]);
        if (handoff_crc_frame(query, len) != crc || query[0] != 0x12 ||
            handoff_request_id(query) != request_ids[i] || query_id != k - 1) {
          bad += 1;
        }
      }
      uint8_t *request = (uint8_t *)slot.request;
      request[0] = HANDOFF_TAG_QUERY_RESULT;
      put_u64_be(request + 1, request_ids[i]);
      request[9] = (uint8_t)(query_id >> 8);
      request[10] = (uint8_t)query_id;
      uint32_t rows = rows_of(request_ids[i], query_id);
      memcpy(request + 11, &rows, 4);
      uint32_t answer_len = 15;
      uint32_t answer_crc = handoff_crc_frame(request, answer_len);
      memcpy(slot.header + HANDOFF_REQUEST_LEN, &answer_len, 4);
      memcpy(slot.header + HANDOFF_REQUEST_CRC, &answer_crc, 4);
      handoff_store(slot.header, HANDOFF_REPLY, g + k);
      answered_queries[i] += 1;
      queries += 1;
    }
  }
  atomic_store(&stop, 1);
  for (int p = 0; p < PROCESSES; p++) pthread_join(threads[p], NULL);
  long ran = 0, twice = 0, precancelled_ran = 0;
  for (long r = 1; r <= rounds; r++) {
    long count = atomic_load(&runs[r]);
    ran += count;
    if (count > 1) twice += 1;
    if (precancelled[r] && count > 0) precancelled_ran += 1;
  }
  free(runs);
  free(precancelled);
  long wronged = atomic_load(&process_bad);
  printf("handoff_worker_tsan rounds=%ld published=%ld answered=%ld answered_queries=%ld "
         "abandoned=%ld precancelled=%ld precancelled_ran=%ld queries=%ld ran=%ld "
         "process_bad=%ld twice=%ld bad=%ld\n", rounds, published, answered,
         answered_queries_runs, abandoned, precancelled_count, precancelled_ran, queries, ran,
         wronged, twice, bad);
  return bad == 0 && twice == 0 && wronged == 0 && abandoned > 0 && queries > 0 &&
                 answered_queries_runs > 0 && precancelled_count > 0 && precancelled_ran == 0
             ? 0
             : 1;
}
