// loadcmd.c - adds, removes or looks for one weak dylib load command in the
// x86_64 part of a Mach-O file (thin or universal), in place. Used by
// install/resolve.sh on DaVinci Resolve's executable, which must be signed
// again afterwards (the signature covers the header). Only the load command
// list changes: the new command goes into the free space after the existing
// ones, and the rest of the file stays byte for byte.
//
//   loadcmd check  FILE DYLIB   exit 0 when FILE loads DYLIB, 1 when not
//   loadcmd add    FILE DYLIB   adds LC_LOAD_WEAK_DYLIB DYLIB (nothing to do
//   when present) loadcmd remove FILE DYLIB   removes it (nothing to do when
//   absent)
// Exit status: 0 done (check: present), 1 check: absent, 2 error, 64 wrong
// usage.
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define HDR_MAX \
  (1u << 20)  // what is read and written: the header and its free space

static int fail(const char* m) {
  fprintf(stderr, "loadcmd: %s\n", m);
  return 2;
}

// Offset of the x86_64 Mach-O inside the file, or -1.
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
  if (magic != FAT_CIGAM) return -1;  // universal files are big-endian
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

typedef struct {
  uint8_t* b;  // HDR_MAX bytes from the start of the x86_64 Mach-O
  uint32_t ncmds, sizeofcmds;
  uint32_t room;      // bytes free after the load commands, before the first
                      // section data
  uint32_t found_at;  // offset of our command, 0 when absent
  uint32_t found_size;
} Hdr;

static int parse(Hdr* h, const char* dylib) {
  struct mach_header_64 mh;
  memcpy(&mh, h->b, sizeof mh);
  if (mh.magic != MH_MAGIC_64 || mh.cputype != CPU_TYPE_X86_64) return 0;
  h->ncmds = mh.ncmds;
  h->sizeofcmds = mh.sizeofcmds;
  if (sizeof mh + (uint64_t)mh.sizeofcmds > HDR_MAX) return 0;
  uint64_t first = HDR_MAX;
  uint32_t off = sizeof mh;
  h->found_at = 0;
  for (uint32_t i = 0; i < mh.ncmds; i++) {
    struct load_command lc;
    if (off + sizeof lc > sizeof mh + mh.sizeofcmds) return 0;
    memcpy(&lc, h->b + off, sizeof lc);
    if (lc.cmdsize < sizeof lc || off + lc.cmdsize > sizeof mh + mh.sizeofcmds)
      return 0;
    if (lc.cmd == LC_SEGMENT_64) {
      struct segment_command_64 sg;
      memcpy(&sg, h->b + off, sizeof sg);
      for (uint32_t s = 0; s < sg.nsects; s++) {
        struct section_64 sc;
        uint64_t so = off + sizeof sg + (uint64_t)s * sizeof sc;
        if (so + sizeof sc > off + lc.cmdsize) return 0;
        memcpy(&sc, h->b + so, sizeof sc);
        if (sc.offset && sc.size && sc.offset < first) first = sc.offset;
      }
    }
    if (lc.cmd == LC_LOAD_WEAK_DYLIB || lc.cmd == LC_LOAD_DYLIB) {
      struct dylib_command dc;
      memcpy(&dc, h->b + off, sizeof dc);
      uint32_t no = dc.dylib.name.offset;
      if (no < lc.cmdsize) {
        const char* nm = (const char*)h->b + off + no;
        size_t max = lc.cmdsize - no;
        if (strnlen(nm, max) < max && !strcmp(nm, dylib)) {
          h->found_at = off;
          h->found_size = lc.cmdsize;
        }
      }
    }
    off += lc.cmdsize;
  }
  uint64_t end = sizeof mh + (uint64_t)mh.sizeofcmds;
  if (first < end) return 0;
  h->room = (uint32_t)(first - end);
  return 1;
}

int main(int argc, char** argv) {
  if (argc != 4)
    return fprintf(stderr, "usage: loadcmd check|add|remove FILE DYLIB\n"), 64;
  const char *cmd = argv[1], *file = argv[2], *dylib = argv[3];
  int add = !strcmp(cmd, "add"), rem = !strcmp(cmd, "remove"),
      chk = !strcmp(cmd, "check");
  if (!add && !rem && !chk)
    return fprintf(stderr, "usage: loadcmd check|add|remove FILE DYLIB\n"), 64;
  if (dylib[0] != '/' || strlen(dylib) > 900)
    return fail("DYLIB must be an absolute path");
  int fd = open(file, chk ? O_RDONLY : O_RDWR);
  if (fd < 0)
    return fprintf(stderr, "loadcmd: %s: %s\n", file, strerror(errno)), 2;
  long long base = x86_offset(fd);
  if (base < 0) return close(fd), fail("no x86_64 Mach-O in the file");
  Hdr h = {.b = calloc(1, HDR_MAX)};
  if (!h.b) return close(fd), fail("out of memory");
  ssize_t got = pread(fd, h.b, HDR_MAX, base);
  if (got < (ssize_t)sizeof(struct mach_header_64))
    return close(fd), fail("cannot read the header");
  if (!parse(&h, dylib))
    return close(fd), fail("not a Mach-O header this tool understands");
  if (chk) return close(fd), h.found_at ? 0 : 1;
  struct mach_header_64 mh;
  memcpy(&mh, h.b, sizeof mh);
  uint32_t end = sizeof mh + h.sizeofcmds;
  if (add) {
    if (h.found_at) return close(fd), 0;
    uint32_t size =
        (uint32_t)((sizeof(struct dylib_command) + strlen(dylib) + 1 + 7) &
                   ~7u);
    if (size > h.room)
      return close(fd), fail("no free space after the load commands");
    struct dylib_command dc = {
        LC_LOAD_WEAK_DYLIB, size, {{sizeof dc}, 2, 0x10000, 0x10000}};
    memset(h.b + end, 0, size);
    memcpy(h.b + end, &dc, sizeof dc);
    memcpy(h.b + end + sizeof dc, dylib, strlen(dylib));
    mh.ncmds++;
    mh.sizeofcmds += size;
  } else {
    if (!h.found_at) return close(fd), 0;
    memmove(h.b + h.found_at, h.b + h.found_at + h.found_size,
            end - h.found_at - h.found_size);
    memset(h.b + end - h.found_size, 0, h.found_size);
    mh.ncmds--;
    mh.sizeofcmds -= h.found_size;
  }
  memcpy(h.b, &mh, sizeof mh);
  uint32_t len = end + (add ? mh.sizeofcmds - h.sizeofcmds : 0);
  if (pwrite(fd, h.b, len, base) != (ssize_t)len || fsync(fd) != 0)
    return close(fd), fail("cannot write the header");
  close(fd);
  return 0;
}
