// Rule H, the hand-off: the process side of both regions, in C.
//
// What `shm.c` (the TypeScript adapter's native code) runs for the
// request region and the worker region, written without Node-API so that
// a test can run the same functions on two threads under ThreadSanitizer
// (test/handoff_tsan.c). The Zig twin is src/framework/shm_process.zig;
// the servers are src/framework/shm_bus.zig (requests) and
// src/framework/worker_dispatch.zig (workers); the layout is
// packages/vectors/shm_layout.json (handoff_region), written from
// src/framework/shm_layout.zig. TypeScript reads and writes no word of
// either region itself.
//
// Either the server or one process holds a slot, and holding moves by
// a single store. The server writes the frame, its length and CRC and
// `owner`, then publishes with `assignment = g`. The process returns
// the slot with `done = g`, its final store for g; after that it does
// not touch the slot at all. `cancel = g` is a request to stop, and
// the slot stays the process's. Inside a worker's run the two sides take
// turns: the process hands over with `turn = g + k` (its k-th QUERY in
// the answer area), the server hands back with `reply = g + k` (the
// QUERY_RESULT in the request area). The six words are atomics, loaded
// and stored sequentially consistent; lengths, CRCs and the areas are
// plain memory, which each side touches only while it holds the slot
// (or, in a run, has the turn). No compare-and-swap, no fence.

#ifndef SHM_HANDOFF_H
#define SHM_HANDOFF_H

#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// A lock-based 8-byte atomic is atomic only inside the process that
// owns the lock, which is useless across two processes.
_Static_assert(__atomic_always_lock_free(8, 0), "a u64 atomic must be lock-free");
#if !defined(__BYTE_ORDER__) || __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "little-endian hosts only: the header's words are little-endian"
#endif

// The layout (shm_layout.json, handoff_region). The TypeScript client
// passes the generated values in and `handoff_layout_check` compares
// them with these, so that the three cannot drift apart unseen.
#define HANDOFF_BLOCK_SIZE    65536u
// The region's header, a slot's header, and where a slot's request area
// begins: each one block (shm_layout.json, handoff_region:
// region_header_size, slot_header.size, request_area_offset). The map
// below lays the region out by these.
#define HANDOFF_REGION_HEADER_SIZE  HANDOFF_BLOCK_SIZE
#define HANDOFF_SLOT_HEADER_SIZE    HANDOFF_BLOCK_SIZE
#define HANDOFF_REQUEST_AREA_OFFSET HANDOFF_SLOT_HEADER_SIZE
#define HANDOFF_ASSIGNMENT    0
#define HANDOFF_OWNER         8
#define HANDOFF_CANCEL        16
#define HANDOFF_REPLY         24
#define HANDOFF_DONE          32
#define HANDOFF_TURN          40
#define HANDOFF_REQUEST_LEN   48
#define HANDOFF_REQUEST_CRC   52
#define HANDOFF_RESPONSE_LEN  56
#define HANDOFF_RESPONSE_CRC  60
#define HANDOFF_SLOTS_MAX     32u
// A run's exchanges, g + 1 to g + 65: its queries (worker_queries_max)
// and the one past them (shm_layout.zig, exchanges_max), below the
// assignment step of 128.
#define HANDOFF_EXCHANGES_MAX 65u
#define HANDOFF_ASSIGNMENT_STEP 128u
_Static_assert(HANDOFF_EXCHANGES_MAX < HANDOFF_ASSIGNMENT_STEP, "a run's exchanges fit a step");

// Self-contained CRC32 (IEEE 802.3 / ISO-HDLC, polynomial 0xEDB88320),
// the table computed at first use and checked against a known vector
// (`handoff_crc_self_test`): a table typed in by hand once went wrong
// byte by byte. Same algorithm as zlib's crc32() and Zig's
// std.hash.crc.Crc32.
static uint32_t handoff_crc_table[256];
static int handoff_crc_ready = 0;

static inline void handoff_crc_init(void) {
  for (uint32_t n = 0; n < 256; n++) {
    uint32_t c = n;
    for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
    handoff_crc_table[n] = c;
  }
  handoff_crc_ready = 1;
}

static inline uint32_t handoff_crc32(uint32_t crc, const uint8_t *buf, uint32_t len) {
  crc = ~crc;
  for (uint32_t i = 0; i < len; i++) crc = handoff_crc_table[(crc ^ buf[i]) & 0xFF] ^ (crc >> 8);
  return ~crc;
}

// CRC32 over len_bytes ++ payload_bytes (TB convention). The table is
// made once, by `handoff_crc_self_test`, before any frame is read.
static inline uint32_t handoff_crc_frame(const uint8_t *payload, uint32_t len) {
  if (!handoff_crc_ready) {
    fprintf(stderr, "FATAL: shm: a CRC before handoff_crc_self_test made its table\n");
    abort();
  }
  uint8_t len_bytes[4];
  memcpy(len_bytes, &len, 4); // LE
  uint32_t c = handoff_crc32(0, len_bytes, 4);
  if (len > 0) c = handoff_crc32(c, payload, len);
  return c;
}

// Raw CRC32("hello") and the framed CRC of "hello": the same vector
// is asserted in Zig (worker_dispatch.zig) and TypeScript
// (shm_layout.ts). Aborts on a mismatch: every frame would fail.
static inline void handoff_crc_self_test(void) {
  if (!handoff_crc_ready) handoff_crc_init();
  const uint8_t hello[] = "hello";
  uint32_t raw = handoff_crc32(0, hello, 5);
  uint32_t framed = handoff_crc_frame(hello, 5);
  if (raw != 0x3610A686u || framed != 0x5CAC007Au) {
    fprintf(stderr, "FATAL: CRC32 drift (raw 0x%08X, framed 0x%08X)\n", raw, framed);
    abort();
  }
}

static inline uint64_t handoff_load(const uint8_t *header, uint32_t offset) {
  return __atomic_load_n((const uint64_t *)(header + offset), __ATOMIC_SEQ_CST);
}

static inline void handoff_store(uint8_t *header, uint32_t offset, uint64_t value) {
  __atomic_store_n((uint64_t *)(header + offset), value, __ATOMIC_SEQ_CST);
}

// What a process keeps of each slot, in its own memory. `held` is the
// assignment it holds the slot under: set as it takes a CALL of its
// own, 0 again as it stores `done`. Every call below but the take
// refuses an assignment not held, so nothing reaches a slot after its
// `done`, or a slot given to another process since. In a worker's run,
// `handed` and `replied` say whose turn it is: the run's k-th QUERY is
// handed over only as the first (k = 1, none handed yet) or as the one
// after the last whose reply was taken; a reply is taken only for the
// QUERY that stands.
typedef struct {
  uint64_t seen;    // the assignment it looked at most recently
  uint64_t ran;     // the request id it ran most recently in this slot
  uint64_t held;    // the assignment it holds the slot under, or 0
  uint64_t handed;  // the k of the run's last QUERY handed over, or 0
  int replied;      // that QUERY's reply was taken
} handoff_holder;

// Whether the process holds the slot under assignment `a`.
static inline int handoff_held(const handoff_holder *holder, uint64_t a) {
  return a != 0 && holder->held == a;
}

// A slot, as the process mapped it: its header block and answer area
// read-write, its request area read-only.
typedef struct {
  uint8_t *header;
  const uint8_t *request;
  uint8_t *response;
  uint32_t frame_max;
} handoff_slot;

typedef enum {
  HANDOFF_NONE = 0,     // nothing new
  HANDOFF_OTHER = 1,    // a new assignment, another process's
  HANDOFF_FINISHED = 2, // this process's, finished with nothing as taken
  HANDOFF_CALL = 3,     // this process's, to run: `copy` holds the CALL
} handoff_taken;

// CALL frame layout: [tag:1][request_id:8 BE][name_len:2 BE][name][args...]
#define HANDOFF_TAG_CALL 0x10
#define HANDOFF_CALL_HEADER 11

static inline uint64_t handoff_request_id(const uint8_t *frame) {
  uint64_t id = 0;
  for (int i = 1; i <= 8; i++) id = (id << 8) | frame[i];
  return id;
}

// Finish assignment `a` with the `len` bytes at `answer` (0: finished
// with nothing; `answer` is the process's own memory, never the slot):
// checked first, then the bytes copied into the answer area, their
// length and CRC, then `done = a`, last. 1 when finished. Refused, and
// nothing stored: 0 when the process does not hold the slot under `a`
// (finished already, or never taken; nothing loaded either), and -1
// when a QUERY of the run stands unanswered and the run was not
// stopped: from its `turn` to its `reply` the answer area, its length
// and its CRC are the server's to read, and a RESULT written there
// would land under the server's copy of the QUERY. (After a stop the
// server reads nothing but `done`.) While the process holds the slot the server
// may store only `cancel` (and, in a run, `reply`), so `assignment` and
// `owner` must still be ours; if not, the server is broken and we abort
// before any write. Once `done` is stored the slot is left alone, and
// the process holds nothing of it.
//
// No read-back of the length and CRC: nothing else stores into them
// while the process holds the slot, and a plain load after a plain
// store is folded by the compiler into the value just stored, so it
// would check nothing. The server checks both on its own copy.
static inline int handoff_finish(const handoff_slot *slot, handoff_holder *holder, uint64_t a,
                                 uint64_t process, const uint8_t *answer, uint32_t len) {
  if (!handoff_held(holder, a)) return 0;
  if (len > slot->frame_max || (len > 0 && answer == NULL)) abort();
  if (holder->handed != 0 && !holder->replied &&
      handoff_load(slot->header, HANDOFF_CANCEL) != a) {
    return -1;
  }
  if (handoff_load(slot->header, HANDOFF_ASSIGNMENT) != a ||
      handoff_load(slot->header, HANDOFF_OWNER) != process) {
    fprintf(stderr, "FATAL: shm: a slot taken from this process before it finished\n");
    abort();
  }
  if (handoff_load(slot->header, HANDOFF_DONE) == a) {
    fprintf(stderr, "FATAL: shm: an assignment finished twice\n");
    abort();
  }
  uint32_t crc = handoff_crc_frame(answer, len);
  if (answer != NULL && len > 0) memcpy(slot->response, answer, len);
  memcpy(slot->header + HANDOFF_RESPONSE_LEN, &len, 4);
  memcpy(slot->header + HANDOFF_RESPONSE_CRC, &crc, 4);
  holder->held = 0;
  holder->handed = 0;
  holder->replied = 0;
  handoff_store(slot->header, HANDOFF_DONE, a);
  return 1;
}

// A finish the caller knows is its to make (it holds the slot): a
// refusal there is this process's own bug.
static inline void handoff_finish_held(const handoff_slot *slot, handoff_holder *holder,
                                       uint64_t a, uint64_t process, const uint8_t *answer,
                                       uint32_t len) {
  if (handoff_finish(slot, holder, a, process, answer, len) != 1) {
    fprintf(stderr, "FATAL: shm: a finish of a slot this process does not hold, or while its "
                    "QUERY stands\n");
    abort();
  }
}

// Take the slot's assignment (the guide's "Process takes"):
//   1. load `assignment`: 0, or `seen`, is nothing new;
//   2. load `owner`;
//   3. load `assignment` again: another number means `owner` may be a
//      later publish's: nothing now, looked at again next poll;
//   4. `seen` = it; another owner is another process's; this
//      process's is held from here (`holder->held`);
//   5. copy `request_len` bytes into `copy` (the process's own) and
//      check the length, the CRC and the tag on the copy;
//   6. the request id run last on the slot is not run again;
//   7. `cancel` equal to it is not run;
//   8. the CALL, in `copy`, to run.
// At 5, 6 and 7 the process finishes with nothing before returning.
static inline handoff_taken handoff_take(
    const handoff_slot *slot, handoff_holder *holder, uint64_t process,
    uint8_t *copy, uint32_t *copy_len, uint64_t *taken) {
  uint64_t a = handoff_load(slot->header, HANDOFF_ASSIGNMENT);
  if (a == 0 || a == holder->seen) return HANDOFF_NONE;
  uint64_t owner = handoff_load(slot->header, HANDOFF_OWNER);
  if (handoff_load(slot->header, HANDOFF_ASSIGNMENT) != a) return HANDOFF_NONE;
  holder->seen = a;
  if (owner != process) return HANDOFF_OTHER;
  // A new assignment of this process's in a slot it still holds: the
  // server gave the slot again before this process's `done`.
  if (holder->held != 0) {
    fprintf(stderr, "FATAL: shm: a slot taken from this process before it finished: "
                    "published again while it held it\n");
    abort();
  }
  holder->held = a;
  holder->handed = 0;
  holder->replied = 0;
  *taken = a;

  uint32_t request_len, request_crc;
  memcpy(&request_len, slot->header + HANDOFF_REQUEST_LEN, 4);
  memcpy(&request_crc, slot->header + HANDOFF_REQUEST_CRC, 4);
  if (request_len > slot->frame_max) goto finished;
  memcpy(copy, slot->request, request_len);
  if (handoff_crc_frame(copy, request_len) != request_crc) goto finished;
  if (request_len < HANDOFF_CALL_HEADER || copy[0] != HANDOFF_TAG_CALL) goto finished;
  uint16_t name_len = (uint16_t)(((uint16_t)copy[9] << 8) | copy[10]);
  if ((uint32_t)HANDOFF_CALL_HEADER + name_len > request_len) goto finished;
  uint64_t request_id = handoff_request_id(copy);
  if (request_id == holder->ran) goto finished;
  holder->ran = request_id;
  if (handoff_load(slot->header, HANDOFF_CANCEL) == a) goto finished;
  *copy_len = request_len;
  return HANDOFF_CALL;

finished:
  handoff_finish_held(slot, holder, a, process, NULL, 0);
  return HANDOFF_FINISHED;
}

// =====================================================================
// The worker region: a run's turns. The take and the finish are the
// ones above (`handoff_take`, `handoff_finish`); a run's queries are
// these.
// =====================================================================

typedef enum {
  HANDOFF_STOOD = 0,   // the QUERY stands: the turn is the server's
  HANDOFF_STOPPED = 1, // `cancel = g`: refused, and nothing stored
  HANDOFF_QUERY_REFUSED = 2, // not this process's turn under `a`: nothing loaded or stored
} handoff_stood;

// QUERY_RESULT frame layout: [tag:1][request_id:8 BE][query_id:2 BE][row set]
#define HANDOFF_TAG_QUERY_RESULT 0x13
#define HANDOFF_QUERY_RESULT_HEADER 11

// While the process holds the slot the server stores only `cancel`
// and, on its turn, `reply`: `assignment` and `owner` must still be
// this run's, or the server is broken and storing anything could do
// harm.
static inline void handoff_turn_held(const handoff_slot *slot, uint64_t a, uint64_t process) {
  if (handoff_load(slot->header, HANDOFF_ASSIGNMENT) != a ||
      handoff_load(slot->header, HANDOFF_OWNER) != process) {
    fprintf(stderr, "FATAL: shm: a worker slot taken from this process in its run\n");
    abort();
  }
}

// Hand the turn to the server with the run's k-th QUERY (k from 1):
//   0. refused unless the process holds the slot under `a` and the turn
//      is its own: k = 1 with no QUERY handed over yet, or k = the last
//      one's + 1 with that one's reply taken (`holder`, the process's
//      own memory): a QUERY handed over while another stands would be
//      written into the area the server may be copying;
//   1. load `cancel`: `a` refuses the query, and nothing is stored;
//   2. the QUERY's `len` bytes in the answer area, its length and CRC,
//      then `turn = a + k`, last. No read-back (`handoff_finish` says
//      why).
static inline handoff_stood handoff_query(const handoff_slot *slot, handoff_holder *holder,
                                          uint64_t a, uint64_t process, uint64_t k,
                                          const uint8_t *query, uint32_t len) {
  if (len == 0 || len > slot->frame_max) abort();
  if (!handoff_held(holder, a)) return HANDOFF_QUERY_REFUSED;
  if (k == 0 || k > HANDOFF_EXCHANGES_MAX || k != holder->handed + 1) return HANDOFF_QUERY_REFUSED;
  if (holder->handed != 0 && !holder->replied) return HANDOFF_QUERY_REFUSED;
  handoff_turn_held(slot, a, process);
  if (handoff_load(slot->header, HANDOFF_CANCEL) == a) return HANDOFF_STOPPED;
  memcpy(slot->response, query, len);
  uint32_t crc = handoff_crc_frame(query, len);
  memcpy(slot->header + HANDOFF_RESPONSE_LEN, &len, 4);
  memcpy(slot->header + HANDOFF_RESPONSE_CRC, &crc, 4);
  holder->handed = k;
  holder->replied = 0;
  handoff_store(slot->header, HANDOFF_TURN, a + k);
  return HANDOFF_STOOD;
}

typedef enum {
  HANDOFF_WAITING = 0,       // the turn is still the server's
  HANDOFF_REPLY_STOPPED = 1, // `cancel = g`: the query is refused
  HANDOFF_ANSWER = 2,        // `reply = g + k`: `copy` holds the QUERY_RESULT
  HANDOFF_BROKEN = 3,        // `reply = g + k`, and not this query's QUERY_RESULT
  HANDOFF_REPLY_REFUSED = 4, // no k-th QUERY of `a` stands unanswered: nothing loaded
} handoff_reply;

// One look of a process waiting on its k-th QUERY: refused unless the
// process holds the slot under `a` and its k-th QUERY is the one
// handed over and not yet answered; `cancel == a` is stopped (looked at
// first); `reply == a + k`: the request area copied into `copy` (the
// process's own, `frame_max` bytes), its length, CRC, tag, request id
// and query id checked on the copy. The turn is the process's again
// either way but waiting (and stopped, after which it hands nothing
// over: the run finishes).
static inline handoff_reply handoff_reply_take(const handoff_slot *slot, handoff_holder *holder,
                                               uint64_t a, uint64_t k, uint64_t request_id,
                                               uint16_t query_id, uint8_t *copy,
                                               uint32_t *copy_len) {
  if (!handoff_held(holder, a)) return HANDOFF_REPLY_REFUSED;
  if (k == 0 || k != holder->handed || holder->replied) return HANDOFF_REPLY_REFUSED;
  if (handoff_load(slot->header, HANDOFF_CANCEL) == a) return HANDOFF_REPLY_STOPPED;
  if (handoff_load(slot->header, HANDOFF_REPLY) != a + k) return HANDOFF_WAITING;
  holder->replied = 1;
  uint32_t len, crc;
  memcpy(&len, slot->header + HANDOFF_REQUEST_LEN, 4);
  memcpy(&crc, slot->header + HANDOFF_REQUEST_CRC, 4);
  if (len < HANDOFF_QUERY_RESULT_HEADER || len > slot->frame_max) return HANDOFF_BROKEN;
  memcpy(copy, slot->request, len);
  if (handoff_crc_frame(copy, len) != crc) return HANDOFF_BROKEN;
  if (copy[0] != HANDOFF_TAG_QUERY_RESULT) return HANDOFF_BROKEN;
  if (handoff_request_id(copy) != request_id) return HANDOFF_BROKEN;
  if ((uint16_t)(((uint16_t)copy[9] << 8) | copy[10]) != query_id) return HANDOFF_BROKEN;
  *copy_len = len;
  return HANDOFF_ANSWER;
}

// A region (requests or workers) as a process maps it: every byte from a
// read-write descriptor, then the region's header and each slot's
// request area again over themselves (MAP_FIXED), read-only, from a
// second, read-only descriptor of the same object. Any store into a
// request area then crashes the process, and mprotect cannot turn
// writing back on, since the kernel will not grant PROT_WRITE to a
// shared map of a descriptor without write access. Both descriptors
// are closed afterwards.
// Returns NULL on success, or why it failed.
typedef struct {
  uint8_t *memory;
  size_t size;
  uint32_t slot_count;
  uint32_t frame_max;
} handoff_map;

static inline const char *handoff_map_open(const char *name, uint32_t slots_max,
                                           handoff_map *map) {
  if (slots_max == 0 || slots_max > HANDOFF_SLOTS_MAX) return "invalid slots_max";
  const char *failure = NULL;
  int fd_write = shm_open(name, O_RDWR, 0);
  if (fd_write < 0) return "shm_open (read-write) failed";
  int fd_read = shm_open(name, O_RDONLY, 0);
  if (fd_read < 0) {
    close(fd_write);
    return "shm_open (read-only) failed";
  }
  struct stat stat_write, stat_read;
  uint8_t *memory = MAP_FAILED;
  size_t size = 0;
  if (fstat(fd_write, &stat_write) != 0 || fstat(fd_read, &stat_read) != 0) {
    failure = "fstat failed";
    goto done;
  }
  // The two opens are one object: a name unlinked and made again
  // between them would give two.
  if (stat_write.st_ino != stat_read.st_ino || stat_write.st_dev != stat_read.st_dev) {
    failure = "the two opens of the region are not one object";
    goto done;
  }
  if ((uint64_t)stat_write.st_size < HANDOFF_REGION_HEADER_SIZE) {
    failure = "the region is shorter than its header";
    goto done;
  }
  // The region's header: slot_count (u16 LE at 0) and frame_max (u32
  // LE at 4), read from a read-only map.
  void *header = mmap(NULL, HANDOFF_REGION_HEADER_SIZE, PROT_READ, MAP_SHARED, fd_read, 0);
  if (header == MAP_FAILED) {
    failure = "mmap of the header failed";
    goto done;
  }
  uint16_t slot_count;
  uint32_t frame_max;
  memcpy(&slot_count, (uint8_t *)header + 0, 2);
  memcpy(&frame_max, (uint8_t *)header + 4, 4);
  munmap(header, HANDOFF_REGION_HEADER_SIZE);
  if (slot_count == 0 || slot_count > slots_max) {
    failure = "invalid slot_count in the region's header";
    goto done;
  }
  if (frame_max == 0 || frame_max % HANDOFF_BLOCK_SIZE != 0 || frame_max > 32u * 1024 * 1024) {
    failure = "invalid frame_max in the region's header";
    goto done;
  }
  size_t slot_size = (size_t)HANDOFF_SLOT_HEADER_SIZE + 2 * (size_t)frame_max;
  size = (size_t)HANDOFF_REGION_HEADER_SIZE + (size_t)slot_count * slot_size;
  // Mapping past the end of the object would only fail later, as a
  // SIGBUS on first access; refuse it here instead.
  if ((uint64_t)stat_write.st_size < size) {
    failure = "the region is shorter than its header says";
    goto done;
  }
  memory = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd_write, 0);
  if (memory == MAP_FAILED) {
    failure = "mmap of the region failed";
    goto done;
  }
  if (mmap(memory, HANDOFF_REGION_HEADER_SIZE, PROT_READ, MAP_SHARED | MAP_FIXED, fd_read, 0) !=
      (void *)memory) {
    failure = "mmap of the region's header, read-only, failed";
    goto done;
  }
  for (uint32_t i = 0; i < slot_count; i++) {
    size_t offset = (size_t)HANDOFF_REGION_HEADER_SIZE + (size_t)i * slot_size +
                    HANDOFF_REQUEST_AREA_OFFSET;
    void *at = memory + offset;
    if (mmap(at, frame_max, PROT_READ, MAP_SHARED | MAP_FIXED, fd_read, (off_t)offset) != at) {
      failure = "mmap of a request area, read-only, failed";
      goto done;
    }
  }
  map->memory = memory;
  map->size = size;
  map->slot_count = slot_count;
  map->frame_max = frame_max;

done:
  if (failure != NULL && memory != MAP_FAILED) munmap(memory, size);
  close(fd_write);
  close(fd_read);
  return failure;
}

// Slot `index` of a mapped region.
static inline handoff_slot handoff_map_slot(const handoff_map *map, uint32_t index) {
  size_t slot_size = (size_t)HANDOFF_SLOT_HEADER_SIZE + 2 * (size_t)map->frame_max;
  uint8_t *header = map->memory + HANDOFF_REGION_HEADER_SIZE + (size_t)index * slot_size;
  handoff_slot slot = {
    .header = header,
    .request = header + HANDOFF_REQUEST_AREA_OFFSET,
    .response = header + HANDOFF_REQUEST_AREA_OFFSET + map->frame_max,
    .frame_max = map->frame_max,
  };
  return slot;
}

#endif
