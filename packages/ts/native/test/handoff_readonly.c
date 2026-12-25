// The native poll's map of the request region (shm_handoff.h,
// `handoff_map_open`): request areas and the region's header are
// mapped read-only, from a descriptor opened read-only. A store into
// one is a fault, and mprotect cannot make it writable; the answer
// area and the slot's header block stay writable, and what the server
// writes is read through the read-only map. Linux and macOS.
//
// Build and run (src/scripts/handoff_checks.sh):
//   cc -O1 -g -I packages/ts/native packages/ts/native/test/handoff_readonly.c -o readonly
//   ./readonly
#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <sys/wait.h>

#include "shm_handoff.h"

static int failed = 0;
static void check(const char *name, int ok) {
  printf("  %s: %s\n", name, ok ? "OK" : "FAILED");
  if (!ok) failed++;
}

// Run `store` in a child; how the child ended: 0, or the signal.
static int in_child(void (*store)(uint8_t *), uint8_t *at) {
  pid_t pid = fork();
  if (pid == 0) {
    store(at);
    _exit(0);
  }
  int status = 0;
  waitpid(pid, &status, 0);
  if (WIFSIGNALED(status)) return WTERMSIG(status);
  return WEXITSTATUS(status) == 0 ? 0 : -1;
}

static void store_byte(uint8_t *at) { *(volatile uint8_t *)at = 0x5a; }

int main(void) {
  handoff_crc_self_test();
  char name[64];
  snprintf(name, sizeof(name), "/tiger-handoff-readonly-%d", (int)getpid());
  const uint32_t slot_count = 2, frame_max = HANDOFF_BLOCK_SIZE;
  const size_t slot_size = HANDOFF_BLOCK_SIZE + 2 * (size_t)frame_max;
  const size_t size = HANDOFF_BLOCK_SIZE + slot_count * slot_size;

  // The server's region: created exclusively, sized, its header written.
  shm_unlink(name);
  int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
  if (fd < 0 || ftruncate(fd, (off_t)size) != 0) {
    perror("the server's region");
    return 2;
  }
  uint8_t *server = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  if (server == MAP_FAILED) return 2;
  uint16_t count16 = (uint16_t)slot_count;
  memcpy(server + 0, &count16, 2);
  memcpy(server + 4, &frame_max, 4);

  handoff_map map = {0};
  const char *failure = handoff_map_open(name, HANDOFF_SLOTS_MAX, &map);
  check("the region maps", failure == NULL);
  if (failure != NULL) {
    fprintf(stderr, "%s\n", failure);
    return 1;
  }
  check("its header is read", map.slot_count == slot_count && map.frame_max == frame_max);
  handoff_slot slot = handoff_map_slot(&map, 1);

  // What the server writes is read through the read-only map.
  server[HANDOFF_BLOCK_SIZE + slot_size + HANDOFF_BLOCK_SIZE + 7] = 0xc3;
  check("the server's bytes are read through the read-only map", slot.request[7] == 0xc3);

  int signal_request = in_child(store_byte, (uint8_t *)slot.request + 7);
  check("a store into a request area faults", signal_request == SIGSEGV || signal_request == SIGBUS);
  int signal_header = in_child(store_byte, map.memory + 8);
  check("a store into the region's header faults",
    signal_header == SIGSEGV || signal_header == SIGBUS);
  check("a store into the answer area does not", in_child(store_byte, slot.response) == 0);
  check("nor into the slot's header block",
    in_child(store_byte, slot.header + HANDOFF_RESPONSE_LEN) == 0);

  errno = 0;
  int lifted = mprotect((void *)slot.request, frame_max, PROT_READ | PROT_WRITE);
  check("mprotect cannot make a request area writable", lifted != 0 && errno == EACCES);
  check("and it is still read-only", in_child(store_byte, (uint8_t *)slot.request) != 0);

  munmap(map.memory, map.size);
  munmap(server, size);
  shm_unlink(name);
  if (failed > 0) {
    printf("%d check(s) failed\n", failed);
    return 1;
  }
  printf("All read-only map checks passed.\n");
  return 0;
}
