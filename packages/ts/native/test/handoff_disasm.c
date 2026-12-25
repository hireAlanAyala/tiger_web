// What `src/scripts/handoff_checks.sh disasm` compiles for aarch64 and
// reads back: the native poll's words (shm_handoff.h) are loaded with
// `ldar` and stored with `stlr`, with no fence. Not part of the addon:
// its functions keep the hand-off's in symbols of their own.
#include "shm_handoff.h"

// As the addon's init does: without it the compiler knows the CRC table
// is never made, and drops every path past the first CRC.
void probe_init(void) { handoff_crc_self_test(); }

uint64_t probe_load(const uint8_t *header) { return handoff_load(header, HANDOFF_DONE); }

void probe_store(uint8_t *header, uint64_t value) { handoff_store(header, HANDOFF_DONE, value); }

__attribute__((noinline)) int c_take(const handoff_slot *slot, handoff_holder *holder,
                                     uint64_t process, uint8_t *copy, uint32_t *len,
                                     uint64_t *taken) {
  return (int)handoff_take(slot, holder, process, copy, len, taken);
}

__attribute__((noinline)) int c_finish(const handoff_slot *slot, handoff_holder *holder,
                                       uint64_t a, uint64_t process, const uint8_t *answer,
                                       uint32_t len) {
  return handoff_finish(slot, holder, a, process, answer, len);
}

// The worker region's turns: a query (`assignment`, `owner`, `cancel`,
// then the store of `turn`) and a look for its reply (`cancel`, `reply`).
// Their refusals (`holder`) load nothing.
__attribute__((noinline)) int c_query(const handoff_slot *slot, handoff_holder *holder,
                                      uint64_t a, uint64_t process, uint64_t k,
                                      const uint8_t *query, uint32_t len) {
  return (int)handoff_query(slot, holder, a, process, k, query, len);
}

__attribute__((noinline)) int c_reply(const handoff_slot *slot, handoff_holder *holder,
                                      uint64_t a, uint64_t k, uint64_t request_id,
                                      uint16_t query_id, uint8_t *copy, uint32_t *len) {
  return (int)handoff_reply_take(slot, holder, a, k, request_id, query_id, copy, len);
}
