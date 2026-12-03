// resolveprobe.c - tells whether vcnresolve.dylib knows this DaVinci Resolve:
// looks for the pieces of patterns.h in the x86_64 __TEXT,__text of the
// executable on disk. Reads only.
//   resolveprobe FILE    prints one line; exit 0 known, 1 not known, 2 error
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "patterns.h"

static long long x86_offset(int fd) {
  uint8_t b[4096];
  if (pread(fd, b, sizeof b, 0) < (ssize_t)sizeof(struct fat_header)) return -1;
  uint32_t magic;
  memcpy(&magic, b, 4);
  if (magic == MH_MAGIC_64) {
    struct mach_header_64 h;
    memcpy(&h, b, sizeof h);
    return h.cputype == CPU_TYPE_X86_64 ? 0 : -1;
  }
  if (magic != FAT_CIGAM) return -1;
  struct fat_header fh;
  memcpy(&fh, b, sizeof fh);
  uint32_t n = OSSwapBigToHostInt32(fh.nfat_arch);
  if (n > (sizeof b - sizeof fh) / sizeof(struct fat_arch)) return -1;
  for (uint32_t i = 0; i < n; i++) {
    struct fat_arch a;
    memcpy(&a, b + sizeof fh + i * sizeof a, sizeof a);
    if ((cpu_type_t)OSSwapBigToHostInt32((uint32_t)a.cputype) ==
        CPU_TYPE_X86_64)
      return OSSwapBigToHostInt32(a.offset);
  }
  return -1;
}

int main(int argc, char** argv) {
  if (argc != 2) return fprintf(stderr, "usage: resolveprobe FILE\n"), 2;
  int fd = open(argv[1], O_RDONLY);
  if (fd < 0) return printf("cannot open %s\n", argv[1]), 2;
  long long base = x86_offset(fd);
  if (base < 0) return printf("no x86_64 code in %s\n", argv[1]), 2;
  struct mach_header_64 mh;
  if (pread(fd, &mh, sizeof mh, base) != sizeof mh || mh.magic != MH_MAGIC_64 ||
      mh.sizeofcmds > (1u << 20))
    return printf("not a Mach-O executable\n"), 2;
  uint8_t* cmds = malloc(mh.sizeofcmds);
  if (!cmds || pread(fd, cmds, mh.sizeofcmds, base + (long long)sizeof mh) !=
                   mh.sizeofcmds)
    return printf("cannot read the load commands\n"), 2;
  uint64_t toff = 0, tsize = 0;
  for (uint32_t i = 0, off = 0; i < mh.ncmds; i++) {
    struct load_command lc;
    if (off + sizeof lc > mh.sizeofcmds) break;
    memcpy(&lc, cmds + off, sizeof lc);
    if (lc.cmdsize < sizeof lc || off + lc.cmdsize > mh.sizeofcmds) break;
    if (lc.cmd == LC_SEGMENT_64) {
      struct segment_command_64 sg;
      memcpy(&sg, cmds + off, sizeof sg);
      for (uint32_t s = 0; s < sg.nsects; s++) {
        struct section_64 sc;
        uint64_t so = off + sizeof sg + (uint64_t)s * sizeof sc;
        if (so + sizeof sc > off + lc.cmdsize) break;
        memcpy(&sc, cmds + so, sizeof sc);
        if (!strncmp(sc.segname, "__TEXT", 16) &&
            !strncmp(sc.sectname, "__text", 16)) {
          toff = sc.offset;
          tsize = sc.size;
        }
      }
    }
    off += lc.cmdsize;
  }
  free(cmds);
  if (!tsize || tsize > (1ull << 31)) return printf("no __TEXT,__text\n"), 2;
  uint8_t* text = malloc(tsize);
  if (!text || pread(fd, text, tsize, base + (long long)toff) != (ssize_t)tsize)
    return printf("cannot read the code\n"), 2;
  close(fd);
  const uint8_t* f;
  int c[4];
  int ok = resolve_known(text, tsize, &f, c);
  if (ok)
    printf("known: VP9 decoder choice at 0x%llx\n",
           (unsigned long long)(f - text) + toff);
  else
    printf(
        "not known: decoder choice found %d times (needs 1), fields %d %d %d "
        "(need each)\n",
        c[0], c[1], c[2], c[3]);
  free(text);
  return ok ? 0 : 1;
}
