// async_test.c - checks the "async" patch without the GPU.
//   1. The on-disk AppleGVAHEVCEncoder, when it is a validated build, holds
//      every byte the patch replaces or copies (sites, record push, worker
//      dispatch).
//   2. With argument <out.s>: writes the cave and the site bytes, built for the
//      plug-in at 0 and the cave at 0x40000, as assembler lines, one section
//      per piece. build.sh disassembles them and compares the listing with
//      tests/async_listing.txt, which was checked by hand against IDA: every
//      jump and call lands on the intended instruction of the plug-in.
#include <fcntl.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include "../tool/patches.h"

static int disk_check(const char* path, const char* where) {
  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    printf("async: no plug-in at %s, disk check skipped\n", where);
    return 0;
  }
  struct stat st;
  fstat(fd, &st);
  const uint8_t* m =
      mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if (m == MAP_FAILED) return 1;
  const struct mach_header_64* mh = (const void*)m;
  const uint8_t* p = (const uint8_t*)(mh + 1);
  char uuid[37] = "";
  for (uint32_t i = 0; mh->magic == MH_MAGIC_64 && i < mh->ncmds; i++) {
    const struct load_command* lc = (const void*)p;
    if (lc->cmd == LC_UUID)
      uuid_unparse_upper(((const struct uuid_command*)lc)->uuid, uuid);
    p += lc->cmdsize;
  }
  const AsyncBuild* b = async_build(uuid);
  if (!b) {
    printf("async: plug-in %s is not a validated build, disk check skipped\n",
           uuid);
    return 0;
  }
  int fails = 0;
  for (int k = 0; k < kAsyncSites; k++)
    fails += memcmp(m + b->site[k].off, b->site[k].orig, b->site[k].len) != 0;
  fails += memcmp(m + b->pushOff, b->push, kAsyncPushLen) != 0;
  fails += memcmp(m + b->dispOff, b->disp, kAsyncDispLen) != 0;
  printf("async: plug-in %s (%s) at %s: %d of %d pieces differ\n", uuid,
         b->macos, where, fails, kAsyncSites + 2);
  return fails;
}

static void put(FILE* f, const char* name, const uint8_t* p, size_t n) {
  fprintf(f, ".section __TEXT,%s,regular,pure_instructions\n", name);
  for (size_t i = 0; i < n; i++) fprintf(f, ".byte 0x%02x\n", p[i]);
}

// async_test [<out.s> [<uuid>]]: the listing is written for the 26.7.3 build
// unless another validated build's UUID is given. ASYNC_IMAGES: optional
// copies of other plug-in builds (space-separated paths) checked as well.
int main(int argc, char** argv) {
  int fails = disk_check(kWideImage, "this Mac");
  const char* extra = getenv("ASYNC_IMAGES");
  if (extra && *extra) {
    char list[4096];
    snprintf(list, sizeof(list), "%s", extra);
    for (char* t = strtok(list, " "); t; t = strtok(NULL, " "))
      fails += disk_check(t, t);
  }
  if (argc > 1) {
    FILE* f = fopen(argv[1], "w");
    if (!f) return 1;
    const AsyncBuild* b = async_build(
        argc > 2 ? argv[2] : "D2B848E1-ACD9-396B-8948-0882C65F601F");
    uint8_t cave[kAsyncCaveLen], site[kAsyncSites][kAsyncMaxSite];
    if (!b || !async_make(b, 0, 0x40000, cave, site)) return 1;
    // the build tables of 26.7.3 and 26.7.4 must agree (same __TEXT)
    const AsyncBuild* b3 = async_build("D2B848E1-ACD9-396B-8948-0882C65F601F");
    const AsyncBuild* b4 =
        async_build("01F6B94A-A77D-3549-B18B-CBA81F4630B3");
    uint8_t cave3[kAsyncCaveLen], site3[kAsyncSites][kAsyncMaxSite];
    uint8_t cave4[kAsyncCaveLen], site4[kAsyncSites][kAsyncMaxSite];
    if (!b3 || !b4 || !async_make(b3, 0, 0x40000, cave3, site3) ||
        !async_make(b4, 0, 0x40000, cave4, site4) ||
        memcmp(cave3, cave4, sizeof(cave3)) || memcmp(site3, site4, sizeof(site3)))
      fails++;
    put(f, "cave", cave, kAsyncCaveLen);
    static const char* names[kAsyncSites] = {"s_enc", "s_skip", "s_wait",
                                             "s_complete", "s_dtor", "s_pts"};
    for (int k = 0; k < kAsyncSites; k++)
      put(f, names[k], site[k], b->site[k].len);
    fclose(f);
  }
  printf("async_test: %d failures\n", fails);
  return fails ? 1 : 0;
}
