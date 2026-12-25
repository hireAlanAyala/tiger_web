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

__attribute__((noinline)) void c_finish(const handoff_slot *slot, uint64_t a, uint64_t process,
                                        uint32_t len) {
  handoff_finish(slot, a, process, len);
}
