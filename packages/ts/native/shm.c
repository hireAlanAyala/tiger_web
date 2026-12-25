// Minimal N-API addon: mmap shared memory + poll/dispatch/respond.
// All SHM I/O, CRC validation, frame parsing, response writing,
// and the hand-off's words happen in C. JS only runs handler logic.
//
// Cross-platform: uses only POSIX (shm_open, mmap) and atomics.
// No futex — both sides busy-poll.
//
// The request region follows rule H, the hand-off (shm_handoff.h). The
// worker region is mapped whole by `mmapShm` and read by worker_slot.ts,
// on the sequence numbers, until it moves to rule H too.

#include <node_api.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "shm_handoff.h"

// mmap_shm(name, size) → Buffer backed by shared memory
static napi_value mmap_shm(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2];
  napi_get_cb_info(env, info, &argc, args, NULL, NULL);

  // Get name string.
  char name[256];
  size_t name_len;
  napi_get_value_string_utf8(env, args[0], name, sizeof(name), &name_len);

  // Get size.
  int64_t size;
  napi_get_value_int64(env, args[1], &size);

  // Boundary assertions: validate external JS args.
  if (name_len == 0 || name_len >= sizeof(name)) {
    napi_throw_error(env, NULL, "shm name empty or too long");
    return NULL;
  }
  if (size <= 0 || size > 256 * 1024 * 1024) {
    napi_throw_error(env, NULL, "shm size out of range");
    return NULL;
  }

  // Open shared memory.
  int fd = shm_open(name, O_RDWR, 0600);
  if (fd < 0) {
    napi_throw_error(env, NULL, "shm_open failed");
    return NULL;
  }

  // Map it.
  void *ptr = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  if (ptr == MAP_FAILED) {
    napi_throw_error(env, NULL, "mmap failed");
    return NULL;
  }

  // Create an external Buffer backed by the mmap'd memory.
  // The Buffer shares the memory — no copy.
  napi_value buffer;
  napi_create_external_buffer(env, (size_t)size, ptr, NULL, NULL, &buffer);
  return buffer;
}

// =====================================================================
// The request region, rule H: open once, then poll + dispatch + respond
// in one C call. JS only runs the handler.
//
// openRequests(name, processId, layout) → handle
//   name: the region's name, with its leading "/".
//   processId: this process, as it tells the server in READY (BigInt,
//     not 0). A CALL is run only if its slot names this process:
//     another sidecar process polls the same slots.
//   layout: the generated offsets (protocol_generated.ts,
//     RequestRegion), compared with this file's own.
//   The region is mapped from two descriptors of the same object
//   (checked by inode): every byte from a read-write one, then the
//   region's header and each slot's request area over themselves, from
//   one opened read-only, read-only. Writing to a request area then
//   crashes the process, and mprotect cannot make it writable again.
//   The handle's `slotCount` and `frameMax` are the region's.
//
// pollRequests(handle, callback) → how many CALLs were run
//   callback(slotIndex, funcIndex, requestId, argsBuffer) → resultBuffer
//   funcIndex: 0=route, 1=prefetch, 2=handle, 3=render, -1=unknown
//   argsBuffer is a copy: handler code never reads shared memory.
//   Every CALL taken is finished, last, with `done`, whatever the
//   callback did: with its result, or with nothing if it threw, gave
//   no buffer, or gave one longer than the slot (then the poll throws
//   too, after the finish).
// =====================================================================

typedef struct {
  handoff_map map;
  uint64_t process;
  handoff_holder holders[HANDOFF_SLOTS_MAX];
  uint8_t *copy; // frame_max bytes: the process's own copy of a CALL
} requests_map;

static void requests_finalize(napi_env env, void *data, void *hint) {
  (void)env;
  (void)hint;
  requests_map *map = (requests_map *)data;
  munmap(map->map.memory, map->map.size);
  free(map->copy);
  free(map);
}

static int64_t layout_get(napi_env env, napi_value layout, const char *name) {
  napi_value value;
  int64_t result = -1;
  if (napi_get_named_property(env, layout, name, &value) != napi_ok) return -1;
  if (napi_get_value_int64(env, value, &result) != napi_ok) return -1;
  return result;
}

// The generated layout is this file's: a drift between the contract
// file, TypeScript and C is refused here, not discovered as a lost CALL.
static int handoff_layout_check(napi_env env, napi_value layout) {
  return layout_get(env, layout, "blockSize") == HANDOFF_BLOCK_SIZE &&
         layout_get(env, layout, "regionHeaderSize") == HANDOFF_REGION_HEADER_SIZE &&
         layout_get(env, layout, "slotHeaderSize") == HANDOFF_SLOT_HEADER_SIZE &&
         layout_get(env, layout, "requestAreaOffset") == HANDOFF_REQUEST_AREA_OFFSET &&
         layout_get(env, layout, "assignment") == HANDOFF_ASSIGNMENT &&
         layout_get(env, layout, "owner") == HANDOFF_OWNER &&
         layout_get(env, layout, "cancel") == HANDOFF_CANCEL &&
         layout_get(env, layout, "reply") == HANDOFF_REPLY &&
         layout_get(env, layout, "done") == HANDOFF_DONE &&
         layout_get(env, layout, "turn") == HANDOFF_TURN &&
         layout_get(env, layout, "requestLen") == HANDOFF_REQUEST_LEN &&
         layout_get(env, layout, "requestCrc") == HANDOFF_REQUEST_CRC &&
         layout_get(env, layout, "responseLen") == HANDOFF_RESPONSE_LEN &&
         layout_get(env, layout, "responseCrc") == HANDOFF_RESPONSE_CRC;
}

static napi_value requests_fail(napi_env env, const char *message) {
  napi_throw_error(env, NULL, message);
  return NULL;
}

static napi_value open_requests(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
  if (argc != 3) return requests_fail(env, "openRequests takes 3 arguments");

  char name[256];
  size_t name_len = 0;
  if (napi_get_value_string_utf8(env, argv[0], name, sizeof(name), &name_len) != napi_ok ||
      name_len == 0 || name_len >= sizeof(name) - 1) {
    return requests_fail(env, "shm name empty or too long");
  }
  uint64_t process = 0;
  bool lossless = false;
  if (napi_get_value_bigint_uint64(env, argv[1], &process, &lossless) != napi_ok ||
      !lossless || process == 0) {
    return requests_fail(env, "processId must be a BigInt of 64 bits, not 0");
  }
  if (!handoff_layout_check(env, argv[2])) {
    return requests_fail(env, "openRequests: the generated layout is not this addon's: "
                         "rebuild the native addon");
  }

  handoff_map mapped;
  const char *failure = handoff_map_open(name, &mapped);
  if (failure != NULL) return requests_fail(env, failure);

  requests_map *map = calloc(1, sizeof(requests_map));
  uint8_t *copy = malloc(mapped.frame_max);
  if (map == NULL || copy == NULL) {
    munmap(mapped.memory, mapped.size);
    free(map);
    free(copy);
    napi_throw_error(env, NULL, "out of memory");
    return NULL;
  }
  map->map = mapped;
  map->process = process;
  map->copy = copy;

  napi_value handle, external, value;
  napi_create_object(env, &handle);
  napi_create_external(env, map, requests_finalize, NULL, &external);
  napi_set_named_property(env, handle, "map", external);
  napi_create_uint32(env, mapped.slot_count, &value);
  napi_set_named_property(env, handle, "slotCount", value);
  napi_create_uint32(env, mapped.frame_max, &value);
  napi_set_named_property(env, handle, "frameMax", value);
  napi_create_double(env, (double)mapped.size, &value);
  napi_set_named_property(env, handle, "size", value);
  return handle;
}

// Map CALL function name to index. Returns -1 for unknown.
static int func_name_index(const uint8_t *name, uint16_t len) {
  if (len == 5 && memcmp(name, "route", 5) == 0) return 0;
  if (len == 8 && memcmp(name, "prefetch", 8) == 0) return 1;
  if (len == 6 && memcmp(name, "handle", 6) == 0) return 2;
  if (len == 6 && memcmp(name, "render", 6) == 0) return 3;
  if (len == 13 && memcmp(name, "handle_render", 13) == 0) return 4;
  if (len == 14 && memcmp(name, "route_prefetch", 14) == 0) return 5;
  if (len == 18 && memcmp(name, "submitted_prefetch", 18) == 0) return 6;
  return -1;
}

static napi_value poll_requests(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
  if (argc != 2) {
    napi_throw_error(env, NULL, "pollRequests takes 2 arguments");
    return NULL;
  }
  napi_value external;
  requests_map *map = NULL;
  if (napi_get_named_property(env, argv[0], "map", &external) != napi_ok ||
      napi_get_value_external(env, external, (void **)&map) != napi_ok || map == NULL) {
    napi_throw_error(env, NULL, "pollRequests: not a handle of openRequests");
    return NULL;
  }
  napi_value callback = argv[1];
  int found = 0;

  for (uint32_t i = 0; i < map->map.slot_count; i++) {
    handoff_slot slot = handoff_map_slot(&map->map, i);
    uint32_t len = 0;
    uint64_t a = 0;
    handoff_taken taken = handoff_take(&slot, &map->holders[i], map->process, map->copy, &len, &a);
    if (taken != HANDOFF_CALL) continue;

    const uint8_t *frame = map->copy;
    uint64_t request_id = handoff_request_id(frame);
    uint16_t name_len = (uint16_t)(((uint16_t)frame[9] << 8) | frame[10]);
    int func_idx = func_name_index(frame + HANDOFF_CALL_HEADER, name_len);
    uint32_t args_offset = HANDOFF_CALL_HEADER + name_len;
    uint32_t args_len = len - args_offset;

    // The args, a buffer of the process's own: the copy is reused by
    // the next CALL, and a handler may keep what it was given.
    napi_value args_buf;
    void *args_data = NULL;
    if (napi_create_buffer_copy(env, args_len, frame + args_offset, &args_data, &args_buf) !=
        napi_ok) {
      // No buffer to hand on (out of memory): the CALL is not run, the
      // slot is finished with nothing, and the error goes to the poll's
      // caller.
      handoff_finish(&slot, a, map->process, 0);
      napi_throw_error(env, NULL, "pollRequests: the CALL's args could not be copied");
      return NULL;
    }

    // requestId is u64 — passed as BigInt (u32 wrapped at 24h sustained 50K rps).
    napi_value js_slot, js_func, js_reqid;
    napi_create_int32(env, (int32_t)i, &js_slot);
    napi_create_int32(env, func_idx, &js_func);
    napi_create_bigint_uint64(env, request_id, &js_reqid);

    napi_value js_args[4] = { js_slot, js_func, js_reqid, args_buf };
    napi_value js_result;
    napi_value global;
    napi_get_global(env, &global);
    napi_status status = napi_call_function(env, global, callback, 4, js_args, &js_result);
    // The callback threw: the slot is finished with nothing, and the
    // exception, pending, goes to whoever called the poll.
    if (status != napi_ok) {
      handoff_finish(&slot, a, map->process, 0);
      return NULL;
    }

    void *result_data = NULL;
    size_t result_len = 0;
    bool is_buf = false;
    napi_is_buffer(env, js_result, &is_buf);
    if (is_buf) {
      napi_get_buffer_info(env, js_result, &result_data, &result_len);
    } else {
      napi_is_typedarray(env, js_result, &is_buf);
      if (is_buf) napi_get_typedarray_info(env, js_result, NULL, &result_len, &result_data, NULL, NULL);
    }
    if (!is_buf) {
      handoff_finish(&slot, a, map->process, 0);
      continue;
    }
    // A result longer than the slot is refused whole: nothing of it is
    // written, and the slot is finished with nothing. The sidecar never
    // builds one (shm_client.ts, answerChecked).
    if (result_len > map->map.frame_max) {
      handoff_finish(&slot, a, map->process, 0);
      char message[128];
      snprintf(message, sizeof(message),
               "pollRequests: a result of %zu bytes for a slot of %u: not written",
               result_len, map->map.frame_max);
      napi_throw_range_error(env, NULL, message);
      return NULL;
    }
    if (result_len > 0) memcpy(slot.response, result_data, result_len);
    handoff_finish(&slot, a, map->process, (uint32_t)result_len);
    found++;
  }

  napi_value js_found;
  napi_create_int32(env, found, &js_found);
  return js_found;
}

// Module init. The CRC's three-way pair assertion against Zig and TS
// (`handoff_crc_self_test`): the same vector is asserted in
// framework/worker_dispatch.zig ("CRC32 cross-language test vector")
// and packages/ts/src/shm_layout.ts (selfTest at module load).
static napi_value init(napi_env env, napi_value exports) {
  handoff_crc_self_test();
  napi_value fn;
  napi_create_function(env, "mmapShm", NAPI_AUTO_LENGTH, mmap_shm, NULL, &fn);
  napi_set_named_property(env, exports, "mmapShm", fn);
  napi_create_function(env, "openRequests", NAPI_AUTO_LENGTH, open_requests, NULL, &fn);
  napi_set_named_property(env, exports, "openRequests", fn);
  napi_create_function(env, "pollRequests", NAPI_AUTO_LENGTH, poll_requests, NULL, &fn);
  napi_set_named_property(env, exports, "pollRequests", fn);
  return exports;
}

NAPI_MODULE(NODE_GYP_MODULE_NAME, init)
