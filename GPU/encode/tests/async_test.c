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
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include "../tool/patches.h"

static int disk_check(void) {
  int fd = open(kWideImage, O_RDONLY);
  if (fd < 0) {
    printf("async: no plug-in on this Mac, disk check skipped\n");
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
  printf("async: plug-in %s (%s) on this Mac: %d of %d pieces differ\n", uuid,
         b->macos, fails, kAsyncSites + 2);
  return fails;
}

static void put(FILE* f, const char* name, const uint8_t* p, size_t n) {
  fprintf(f, ".section __TEXT,%s,regular,pure_instructions\n", name);
  for (size_t i = 0; i < n; i++) fprintf(f, ".byte 0x%02x\n", p[i]);
}

int main(int argc, char** argv) {
  int fails = disk_check();
  if (argc > 1) {
    FILE* f = fopen(argv[1], "w");
    if (!f) return 1;
    const AsyncBuild* b = async_build("D2B848E1-ACD9-396B-8948-0882C65F601F");
    uint8_t cave[kAsyncCaveLen], site[kAsyncSites][kAsyncMaxSite];
    if (!async_make(b, 0, 0x40000, cave, site)) return 1;
    // the build tables of 26.7.3 and 26.7.4 must agree (same __TEXT)
    const AsyncBuild* b4 =
        async_build("01F6B94A-A77D-3549-B18B-CBA81F4630B3");
    uint8_t cave4[kAsyncCaveLen], site4[kAsyncSites][kAsyncMaxSite];
    if (!b4 || !async_make(b4, 0, 0x40000, cave4, site4) ||
        memcmp(cave, cave4, sizeof(cave)) || memcmp(site, site4, sizeof(site)))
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
