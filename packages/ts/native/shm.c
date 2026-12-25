// Minimal N-API addon: mmap shared memory + poll/dispatch/respond.
// All SHM I/O, CRC validation, frame parsing, response writing,
// and the hand-off's words happen in C. JS only runs handler logic.
//
// Cross-platform: uses only POSIX (shm_open, mmap) and atomics.
// No futex — both sides busy-poll.
//
// Both regions follow rule H, the hand-off (shm_handoff.h): the request
// region through `openRequests` and `pollRequests`, the worker region
// through `openWorkers` and the worker calls below. TypeScript reads and
// writes no word of either: this file is its one reader. `mmapShm` maps a
// region whole, for a test that plays the server.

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
//     HandoffRegion), compared with this file's own.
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

// openRequests(name, processId, layout) and openWorkers(name,
// processId, layout, slotsMax): the same map and the same handle; the
// worker region's slots are at most `slotsMax` (the generated
// worker_processes_max).
static napi_value region_open(napi_env env, napi_value *argv, uint32_t slots_max);

static napi_value open_requests(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
  if (argc != 3) return requests_fail(env, "openRequests takes 3 arguments");
  return region_open(env, argv, HANDOFF_SLOTS_MAX);
}

static napi_value open_workers(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4];
  napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
  if (argc != 4) return requests_fail(env, "openWorkers takes 4 arguments");
  uint32_t slots_max = 0;
  if (napi_get_value_uint32(env, argv[3], &slots_max) != napi_ok || slots_max == 0 ||
      slots_max > HANDOFF_SLOTS_MAX) {
    return requests_fail(env, "openWorkers: slotsMax must be 1 to 32");
  }
  return region_open(env, argv, slots_max);
}

static napi_value region_open(napi_env env, napi_value *argv, uint32_t slots_max) {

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
    return requests_fail(env, "the generated layout is not this addon's: "
                         "rebuild the native addon");
  }

  handoff_map mapped;
  const char *failure = handoff_map_open(name, slots_max, &mapped);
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
      handoff_finish_held(&slot, &map->holders[i], a, map->process, NULL, 0);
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
      handoff_finish_held(&slot, &map->holders[i], a, map->process, NULL, 0);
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
      handoff_finish_held(&slot, &map->holders[i], a, map->process, NULL, 0);
      continue;
    }
    // A result longer than the slot is refused whole: nothing of it is
    // written, and the slot is finished with nothing. The sidecar never
    // builds one (shm_client.ts, answerChecked).
    if (result_len > map->map.frame_max) {
      handoff_finish_held(&slot, &map->holders[i], a, map->process, NULL, 0);
      char message[128];
      snprintf(message, sizeof(message),
               "pollRequests: a result of %zu bytes for a slot of %u: not written",
               result_len, map->map.frame_max);
      napi_throw_range_error(env, NULL, message);
      return NULL;
    }
    // Checked, then copied into the answer area, then `done`.
    handoff_finish_held(&slot, &map->holders[i], a, map->process, (const uint8_t *)result_data,
                        (uint32_t)result_len);
    found++;
  }

  napi_value js_found;
  napi_create_int32(env, found, &js_found);
  return js_found;
}

// =====================================================================
// The worker region, rule H: the worker host's (worker_host.ts) one way
// to its slots. Every call names the slot and the assignment its run was
// taken under; the process is the handle's. What the process holds is
// kept here, per slot (`handoff_holder`): the assignment it holds the
// slot under, from its take to its finish, and in a run whose turn it
// is. Every call but `takeWorker` and `workerHeld` throws, storing and
// loading nothing of the slot, when the slot is not held under that
// assignment (the run finished, or was never this process's), and a
// query or a look for its reply when it is not that query's turn: a
// caller's mistake, which must not reach a slot the server may be
// reading or may have given to another process.
//
// takeWorker(handle) → null | { slot, assignment, requestId, name, args }
//   Looks at every slot once (`handoff_take`): the first CALL that is
//   this process's to run, with copies of its name and args. One it
//   cannot read, has run, or that was cancelled before it ran is
//   finished with nothing as it is taken, and passed over.
// workerCancelled(handle, slot, assignment) → bool: `cancel = g`.
// workerQuery(handle, slot, assignment, k, query) → bool
//   The run's k-th QUERY handed over (`handoff_query`): true, the turn is
//   the server's; false, the run was stopped and nothing was stored.
//   Throws unless k is 1 with no QUERY handed over yet, or the last
//   one's + 1 with its reply taken.
// workerReply(handle, slot, assignment, k, requestId, queryId)
//   → undefined (the turn is still the server's) | null (stopped) |
//     false (an answer that is not this query's) | Buffer (a copy of the
//     QUERY_RESULT). Throws unless the k-th QUERY stands unanswered.
// workerFinish(handle, slot, assignment, result): checked, then the
//   RESULT copied into the answer area, then `done = g`
//   (`handoff_finish`). A result longer than the area is not written:
//   the slot is finished with nothing, and the call throws. Throws, and
//   stores nothing, while a QUERY of the run stands unanswered and the
//   run was not stopped: the answer area is the server's until its
//   reply.
// workerFinishNothing(handle, slot, assignment): `done = g` with
//   nothing; refused as workerFinish is.
// workerHeld(handle, slot, assignment) → bool: `assignment` still reads
//   it, after this process finished: the server has not reclaimed the
//   slot. The one word a process loads of a slot it finished with, as
//   the first step of its next take; nothing else is read or stored.
// =====================================================================

static requests_map *handle_map(napi_env env, napi_value handle) {
  napi_value external;
  requests_map *map = NULL;
  if (napi_get_named_property(env, handle, "map", &external) != napi_ok ||
      napi_get_value_external(env, external, (void **)&map) != napi_ok || map == NULL) {
    napi_throw_error(env, NULL, "not a handle of openWorkers");
    return NULL;
  }
  return map;
}

// The handle, the slot and the assignment every worker call starts with.
static int worker_args(napi_env env, napi_callback_info info, size_t argc_expected, napi_value *argv,
                       requests_map **map, handoff_slot *slot, uint32_t *index, uint64_t *a) {
  size_t argc = argc_expected;
  napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
  if (argc != argc_expected) {
    napi_throw_error(env, NULL, "a worker call with the wrong number of arguments");
    return 0;
  }
  *map = handle_map(env, argv[0]);
  if (*map == NULL) return 0;
  bool lossless = false;
  if (napi_get_value_uint32(env, argv[1], index) != napi_ok || *index >= (*map)->map.slot_count) {
    napi_throw_range_error(env, NULL, "a worker slot past the region");
    return 0;
  }
  if (napi_get_value_bigint_uint64(env, argv[2], a, &lossless) != napi_ok || !lossless ||
      *a == 0) {
    napi_throw_error(env, NULL, "an assignment is a BigInt of 64 bits, not 0");
    return 0;
  }
  *slot = handoff_map_slot(&(*map)->map, *index);
  return 1;
}

// worker_args, and the slot held under the assignment: a run that has
// finished, or was never this process's, reaches nothing of the slot.
static handoff_holder *worker_held_args(napi_env env, napi_callback_info info,
                                        size_t argc_expected, napi_value *argv,
                                        const char *call, requests_map **map,
                                        handoff_slot *slot, uint64_t *a) {
  uint32_t index;
  if (!worker_args(env, info, argc_expected, argv, map, slot, &index, a)) return NULL;
  handoff_holder *holder = &(*map)->holders[index];
  if (!handoff_held(holder, *a)) {
    char message[160];
    snprintf(message, sizeof(message),
             "%s: slot %u is not held under assignment %llu: its run has finished, or was "
             "never this process's",
             call, index, (unsigned long long)*a);
    napi_throw_error(env, NULL, message);
    return NULL;
  }
  return holder;
}

// A worker's finish, refused as a throw (`handoff_finish`): the run's
// QUERY stands unanswered and the run was not stopped. Nothing is stored.
static int worker_finish_checked(napi_env env, const handoff_slot *slot, handoff_holder *holder,
                                 uint64_t a, uint64_t process, const uint8_t *answer,
                                 uint32_t len, const char *call) {
  int finished = handoff_finish(slot, holder, a, process, answer, len);
  if (finished == 1) return 1;
  if (finished == 0) abort(); // worker_held_args checked it held
  char message[200];
  snprintf(message, sizeof(message),
           "%s: QUERY %llu of this run stands unanswered: the answer area is the server's "
           "until its reply, and nothing was stored",
           call, (unsigned long long)holder->handed);
  napi_throw_error(env, NULL, message);
  return 0;
}

static napi_value take_worker(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1];
  napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
  napi_value result;
  napi_get_null(env, &result);
  if (argc != 1) {
    napi_throw_error(env, NULL, "takeWorker takes 1 argument");
    return NULL;
  }
  requests_map *map = handle_map(env, argv[0]);
  if (map == NULL) return NULL;
  for (uint32_t i = 0; i < map->map.slot_count; i++) {
    handoff_slot slot = handoff_map_slot(&map->map, i);
    uint32_t len = 0;
    uint64_t a = 0;
    if (handoff_take(&slot, &map->holders[i], map->process, map->copy, &len, &a) != HANDOFF_CALL) {
      continue;
    }
    const uint8_t *frame = map->copy;
    uint16_t name_len = (uint16_t)(((uint16_t)frame[9] << 8) | frame[10]);
    uint32_t args_offset = HANDOFF_CALL_HEADER + name_len;
    napi_value js_slot, js_a, js_id, js_name, js_args;
    void *data = NULL;
    if (napi_create_buffer_copy(env, name_len, frame + HANDOFF_CALL_HEADER, &data, &js_name) !=
            napi_ok ||
        napi_create_buffer_copy(env, len - args_offset, frame + args_offset, &data, &js_args) !=
            napi_ok) {
      // Not run: finished with nothing, and the error goes to the caller.
      handoff_finish_held(&slot, &map->holders[i], a, map->process, NULL, 0);
      napi_throw_error(env, NULL, "takeWorker: the CALL could not be copied");
      return NULL;
    }
    napi_create_uint32(env, i, &js_slot);
    napi_create_bigint_uint64(env, a, &js_a);
    napi_create_bigint_uint64(env, handoff_request_id(frame), &js_id);
    napi_create_object(env, &result);
    napi_set_named_property(env, result, "slot", js_slot);
    napi_set_named_property(env, result, "assignment", js_a);
    napi_set_named_property(env, result, "requestId", js_id);
    napi_set_named_property(env, result, "name", js_name);
    napi_set_named_property(env, result, "args", js_args);
    return result;
  }
  return result;
}

static napi_value worker_cancelled(napi_env env, napi_callback_info info) {
  napi_value argv[3];
  requests_map *map;
  handoff_slot slot;
  uint64_t a;
  if (worker_held_args(env, info, 3, argv, "workerCancelled", &map, &slot, &a) == NULL) {
    return NULL;
  }
  napi_value result;
  napi_get_boolean(env, handoff_load(slot.header, HANDOFF_CANCEL) == a, &result);
  return result;
}

static napi_value worker_query(napi_env env, napi_callback_info info) {
  napi_value argv[5];
  requests_map *map;
  handoff_slot slot;
  uint64_t a;
  handoff_holder *holder = worker_held_args(env, info, 5, argv, "workerQuery", &map, &slot, &a);
  if (holder == NULL) return NULL;
  uint32_t k = 0;
  if (napi_get_value_uint32(env, argv[3], &k) != napi_ok || k == 0 || k > HANDOFF_EXCHANGES_MAX) {
    napi_throw_range_error(env, NULL, "workerQuery: k is 1 to 65");
    return NULL;
  }
  void *query = NULL;
  size_t query_len = 0;
  bool is_buf = false;
  napi_is_typedarray(env, argv[4], &is_buf);
  if (!is_buf) {
    napi_throw_error(env, NULL, "workerQuery: the QUERY is a Uint8Array");
    return NULL;
  }
  napi_get_typedarray_info(env, argv[4], NULL, &query_len, &query, NULL, NULL);
  if (query_len == 0 || query_len > slot.frame_max) {
    napi_throw_range_error(env, NULL, "workerQuery: a QUERY of 1 byte to the slot's area");
    return NULL;
  }
  handoff_stood stood = handoff_query(&slot, holder, a, map->process, k, query,
                                      (uint32_t)query_len);
  if (stood == HANDOFF_QUERY_REFUSED) {
    char message[200];
    snprintf(message, sizeof(message),
             "workerQuery: QUERY %u is not this run's to hand over: the last handed over is %llu, "
             "%s; one stands at a time, each after the reply to the one before is taken",
             k, (unsigned long long)holder->handed,
             holder->handed == 0 ? "none" : holder->replied ? "its reply taken"
                                                             : "its reply not taken");
    napi_throw_error(env, NULL, message);
    return NULL;
  }
  napi_value result;
  napi_get_boolean(env, stood == HANDOFF_STOOD, &result);
  return result;
}

static napi_value worker_reply(napi_env env, napi_callback_info info) {
  napi_value argv[6];
  requests_map *map;
  handoff_slot slot;
  uint64_t a;
  handoff_holder *holder = worker_held_args(env, info, 6, argv, "workerReply", &map, &slot, &a);
  if (holder == NULL) return NULL;
  uint32_t k = 0, query_id = 0;
  uint64_t request_id = 0;
  bool lossless = false;
  if (napi_get_value_uint32(env, argv[3], &k) != napi_ok || k == 0 || k > HANDOFF_EXCHANGES_MAX ||
      napi_get_value_bigint_uint64(env, argv[4], &request_id, &lossless) != napi_ok ||
      !lossless || napi_get_value_uint32(env, argv[5], &query_id) != napi_ok ||
      query_id > 0xffff) {
    napi_throw_range_error(env, NULL, "workerReply: k 1 to 65, a request id, a query id");
    return NULL;
  }
  uint32_t len = 0;
  napi_value result;
  switch (handoff_reply_take(&slot, holder, a, k, request_id, (uint16_t)query_id, map->copy,
                             &len)) {
    case HANDOFF_REPLY_REFUSED: {
      char message[160];
      snprintf(message, sizeof(message),
               "workerReply: no QUERY %u of this run stands unanswered (the last handed over is "
               "%llu)", k, (unsigned long long)holder->handed);
      napi_throw_error(env, NULL, message);
      return NULL;
    }
    case HANDOFF_WAITING:
      napi_get_undefined(env, &result);
      return result;
    case HANDOFF_REPLY_STOPPED:
      napi_get_null(env, &result);
      return result;
    case HANDOFF_BROKEN:
      napi_get_boolean(env, false, &result);
      return result;
    case HANDOFF_ANSWER: {
      void *data = NULL;
      if (napi_create_buffer_copy(env, len, map->copy, &data, &result) != napi_ok) {
        napi_throw_error(env, NULL, "workerReply: the answer could not be copied");
        return NULL;
      }
      return result;
    }
  }
  abort();
}

static napi_value worker_finish(napi_env env, napi_callback_info info) {
  napi_value argv[4];
  requests_map *map;
  handoff_slot slot;
  uint64_t a;
  handoff_holder *holder = worker_held_args(env, info, 4, argv, "workerFinish", &map, &slot, &a);
  if (holder == NULL) return NULL;
  void *data = NULL;
  size_t len = 0;
  bool is_buf = false;
  napi_is_typedarray(env, argv[3], &is_buf);
  if (!is_buf) {
    if (!worker_finish_checked(env, &slot, holder, a, map->process, NULL, 0, "workerFinish")) {
      return NULL;
    }
    napi_throw_error(env, NULL, "workerFinish: the RESULT is a Uint8Array");
    return NULL;
  }
  napi_get_typedarray_info(env, argv[3], NULL, &len, &data, NULL, NULL);
  if (len == 0 || len > slot.frame_max) {
    if (!worker_finish_checked(env, &slot, holder, a, map->process, NULL, 0, "workerFinish")) {
      return NULL;
    }
    napi_throw_range_error(env, NULL, "workerFinish: a RESULT of 1 byte to the slot's area: "
                           "finished with nothing");
    return NULL;
  }
  // Checked first (held, no QUERY standing, `assignment`, `owner`, not
  // finished), then the RESULT copied into the area, then `done`.
  worker_finish_checked(env, &slot, holder, a, map->process, (const uint8_t *)data,
                        (uint32_t)len, "workerFinish");
  return NULL;
}

static napi_value worker_held(napi_env env, napi_callback_info info) {
  napi_value argv[3];
  requests_map *map;
  handoff_slot slot;
  uint32_t index;
  uint64_t a;
  if (!worker_args(env, info, 3, argv, &map, &slot, &index, &a)) return NULL;
  (void)index;
  napi_value result;
  napi_get_boolean(env, handoff_load(slot.header, HANDOFF_ASSIGNMENT) == a, &result);
  return result;
}

static napi_value worker_finish_nothing(napi_env env, napi_callback_info info) {
  napi_value argv[3];
  requests_map *map;
  handoff_slot slot;
  uint64_t a;
  handoff_holder *holder =
      worker_held_args(env, info, 3, argv, "workerFinishNothing", &map, &slot, &a);
  if (holder == NULL) return NULL;
  worker_finish_checked(env, &slot, holder, a, map->process, NULL, 0, "workerFinishNothing");
  return NULL;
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
  napi_create_function(env, "openWorkers", NAPI_AUTO_LENGTH, open_workers, NULL, &fn);
  napi_set_named_property(env, exports, "openWorkers", fn);
  napi_create_function(env, "takeWorker", NAPI_AUTO_LENGTH, take_worker, NULL, &fn);
  napi_set_named_property(env, exports, "takeWorker", fn);
  napi_create_function(env, "workerCancelled", NAPI_AUTO_LENGTH, worker_cancelled, NULL, &fn);
  napi_set_named_property(env, exports, "workerCancelled", fn);
  napi_create_function(env, "workerQuery", NAPI_AUTO_LENGTH, worker_query, NULL, &fn);
  napi_set_named_property(env, exports, "workerQuery", fn);
  napi_create_function(env, "workerReply", NAPI_AUTO_LENGTH, worker_reply, NULL, &fn);
  napi_set_named_property(env, exports, "workerReply", fn);
  napi_create_function(env, "workerFinish", NAPI_AUTO_LENGTH, worker_finish, NULL, &fn);
  napi_set_named_property(env, exports, "workerFinish", fn);
  napi_create_function(env, "workerFinishNothing", NAPI_AUTO_LENGTH, worker_finish_nothing, NULL,
                       &fn);
  napi_set_named_property(env, exports, "workerFinishNothing", fn);
  napi_create_function(env, "workerHeld", NAPI_AUTO_LENGTH, worker_held, NULL, &fn);
  napi_set_named_property(env, exports, "workerHeld", fn);
  return exports;
}

NAPI_MODULE(NODE_GYP_MODULE_NAME, init)
