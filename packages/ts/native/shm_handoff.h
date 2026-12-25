// Rule H, the hand-off: the process side of the request region, in C.
//
// What `shm.c` (the TypeScript adapter's native poll) runs, written
// without Node-API so that a test can run the same functions on two
// threads under ThreadSanitizer (test/handoff_tsan.c). The Zig twin is
// src/framework/shm_process.zig; the server is src/framework/shm_bus.zig;
// the layout is packages/vectors/shm_layout.json (request_region),
// written from src/framework/shm_layout.zig.
//
// Either the server or one process holds a slot, and holding moves by
// a single store. The server writes the frame, its length and CRC and
// `owner`, then publishes with `assignment = g`. The process returns
// the slot with `done = g`, its final store for g; after that it does
// not touch the slot at all. `cancel = g` is a request to stop, and
// the slot stays the process's. The six words are atomics, loaded and stored
// sequentially consistent; lengths, CRCs and the areas are plain
// memory, which each side touches only while it holds the slot. No
// compare-and-swap, no fence.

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

// The layout (shm_layout.json, request_region). The TypeScript client
// passes the generated values in and `handoff_layout_check` compares
// them with these, so that the three cannot drift apart unseen.
#define HANDOFF_BLOCK_SIZE    65536u
// The region's header, a slot's header, and where a slot's request area
// begins: each one block (shm_layout.json, request_region:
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

// What a process keeps of each slot, in its own memory.
typedef struct {
  uint64_t seen; // the assignment it looked at most recently
  uint64_t ran;  // the request id it ran most recently in this slot
} handoff_holder;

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

// Finish assignment `a`: `len` bytes of answer the process wrote in the
// answer area (0: finished with nothing), their length and CRC read
// back, then `done = a`, last. While the process holds the slot the
// server may store only `cancel`, so `assignment` and `owner` must still
// be ours; if not, the server is broken and we abort instead of
// storing. Once `done` is stored the slot is left alone.
static inline void handoff_finish(const handoff_slot *slot, uint64_t a, uint64_t process, uint32_t len) {
  if (handoff_load(slot->header, HANDOFF_ASSIGNMENT) != a ||
      handoff_load(slot->header, HANDOFF_OWNER) != process) {
    fprintf(stderr, "FATAL: shm: a slot taken from this process before it finished\n");
    abort();
  }
  if (handoff_load(slot->header, HANDOFF_DONE) == a) {
    fprintf(stderr, "FATAL: shm: an assignment finished twice\n");
    abort();
  }
  if (len > slot->frame_max) abort();
  uint32_t crc = handoff_crc_frame(slot->response, len);
  memcpy(slot->header + HANDOFF_RESPONSE_LEN, &len, 4);
  memcpy(slot->header + HANDOFF_RESPONSE_CRC, &crc, 4);
  // The read-back has to come before `done`: after it the slot can
  // already belong to someone else.
  uint32_t len_back, crc_back;
  memcpy(&len_back, slot->header + HANDOFF_RESPONSE_LEN, 4);
  memcpy(&crc_back, slot->header + HANDOFF_RESPONSE_CRC, 4);
  if (len_back != len || crc_back != crc) {
    fprintf(stderr, "FATAL: shm: the answer's length or CRC did not read back\n");
    abort();
  }
  handoff_store(slot->header, HANDOFF_DONE, a);
}

// Take the slot's assignment (the guide's "Process takes"):
//   1. load `assignment`: 0, or `seen`, is nothing new;
//   2. load `owner`;
//   3. load `assignment` again: another number means `owner` may be a
//      later publish's: nothing now, looked at again next poll;
//   4. `seen` = it; another owner is another process's;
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
  handoff_finish(slot, a, process, 0);
  return HANDOFF_FINISHED;
}

// The request region as a process maps it: every byte from a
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

static inline const char *handoff_map_open(const char *name, handoff_map *map) {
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
  if (slot_count == 0 || slot_count > HANDOFF_SLOTS_MAX) {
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
