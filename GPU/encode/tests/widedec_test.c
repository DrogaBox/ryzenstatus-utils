// widedec_test.c - host-only checks for the "widedec" patch table:
//   - each write lies inside its find, the width check's is a six-byte nop where
//     the jne was and the buffer size's is the same four instructions in
//     another order;
//   - unknown UUIDs are rejected and every validated one is found;
//   - for this host's driver, and for each file in WIDEDEC_IMAGES (copies of
//     AMDRadeonVADriver2 from other builds, separated by ':'): both finds
//     occur once in __text; the jne leads to the 4096 check and the code after
//     it is the 8192 one; writing and undoing gives the original bytes back;
//     and Apple's own CalculateDPBSize, run on the CPU before and after the
//     write, gives the right size for every picture size and count.
// Touches no GPU and no other process.
#include <mach-o/loader.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <uuid/uuid.h>

#include "../tool/patches.h"

struct dyld_shared_cache_dylib_text_info {
  uint64_t version;
  uint64_t loadAddressUnslid;
  uint64_t textSegmentSize;
  uuid_t dylibUuid;
  const char* path;
  uint64_t textSegmentOffset;
};
extern int dyld_shared_cache_iterate_text(
    const uuid_t cacheUuid,
    void (^callback)(const struct dyld_shared_cache_dylib_text_info* info));
extern bool _dyld_get_shared_cache_uuid(uuid_t uuid);
extern const void* _dyld_get_shared_cache_range(size_t* length);

static const struct section_64* macho_text(const struct mach_header_64* mh,
                                           size_t avail) {
  if (avail < sizeof(*mh) || mh->magic != MH_MAGIC_64 ||
      mh->sizeofcmds > avail - sizeof(*mh))
    return NULL;
  const uint8_t *p = (const uint8_t*)(mh + 1), *end = p + mh->sizeofcmds;
  for (uint32_t i = 0; i < mh->ncmds && p + sizeof(struct load_command) <= end;
       i++) {
    const struct load_command* c = (const void*)p;
    if (c->cmdsize < sizeof(*c) || p + c->cmdsize > end) return NULL;
    if (c->cmd == LC_SEGMENT_64) {
      const struct segment_command_64* seg = (const void*)c;
      const struct section_64* sec = (const void*)(seg + 1);
      for (uint32_t j = 0;
           j < seg->nsects && (const uint8_t*)(sec + j + 1) <= p + c->cmdsize;
           j++)
        if (!strcmp(sec[j].segname, "__TEXT") &&
            !strcmp(sec[j].sectname, "__text"))
          return &sec[j];
    }
    p += c->cmdsize;
  }
  return NULL;
}

static size_t count_matches(const uint8_t* hay, size_t n, const uint8_t* needle,
                            size_t len, size_t* at) {
  size_t m = 0;
  for (size_t i = 0; i + len <= n; i++)
    if (hay[i] == needle[0] && !memcmp(hay + i, needle, len)) {
      m++;
      *at = i;
    }
  return m;
}

static int fails;
#define CHECK(cond, ...)     \
  do {                       \
    if (!(cond)) {           \
      printf("FAIL: ");      \
      printf(__VA_ARGS__);   \
      printf("\n");          \
      fails++;               \
    }                        \
  } while (0)

// CalculateDPBSize is a leaf without rip-relative code, so a copy of it runs
// anywhere. It reads the picture size at [obj+10h]+7Ch and +80h, the number of
// pictures at obj+28h and "more than 8 bits" (2) at obj+3C8h.
enum { kDpbFnBefore = 0x1f, kDpbFnLen = 0x56 };
static uint32_t (*gFn)(void* obj);
static uint32_t dpb_size(uint32_t w, uint32_t h, uint32_t pictures, bool deep) {
  static uint32_t ctx[64], obj[256];
  void* p = ctx;
  memcpy((uint8_t*)obj + 0x10, &p, sizeof(p));
  ctx[0x7c / 4] = w;
  ctx[0x80 / 4] = h;
  obj[0x28 / 4] = pictures;
  obj[0x3c8 / 4] = deep ? 2 : 1;
  return gFn(obj);
}
static uint64_t up(uint64_t v, uint64_t a) { return (v + a - 1) / a * a; }

// text: a writable copy of the build's __text.
static void check_text(const WidedecBuild* b, uint8_t* text, size_t size,
                       const char* what) {
  size_t cap = 0, dpb = 0;
  size_t mCap = count_matches(text, size, b->capFind, kWidedecCapFindLen, &cap);
  size_t mDpb = count_matches(text, size, b->dpbFind, kWidedecDpbFindLen, &dpb);
  CHECK(mCap == 1 && mDpb == 1, "%s: width check %zu times, size %zu times",
        what, mCap, mDpb);
  if (mCap != 1 || mDpb != 1) return;

  // The jne leads to "mov eax, [rbx+0B320h]", the 4096 limit; the next
  // instruction compares with [rbx+0B324h], the 8192 one.
  int32_t rel;
  memcpy(&rel, text + cap + kWidedecCapOff + 2, 4);
  size_t to = cap + kWidedecCapOff + 6 + (size_t)rel;
  static const uint8_t mov4096[] = {0x8b, 0x83, 0x20, 0xb3, 0x00, 0x00};
  CHECK(to + sizeof(mov4096) <= size &&
            !memcmp(text + to, mov4096, sizeof(mov4096)),
        "%s: the jne does not lead to the 4096 check", what);

  static const uint8_t prologue[] = {0x55, 0x48, 0x89, 0xe5};
  const bool fn = dpb >= kDpbFnBefore &&
                  !memcmp(text + dpb - kDpbFnBefore, prologue, 4) &&
                  text[dpb - kDpbFnBefore + kDpbFnLen - 1] == 0xc3;
  CHECK(fn, "%s: CalculateDPBSize is not where it was", what);

  uint8_t* whole = malloc(size);
  uint8_t* code = mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_PRIVATE | MAP_ANON, -1, 0);
  if (!whole || code == MAP_FAILED || !fn) {
    CHECK(whole && code != MAP_FAILED, "no memory");
    free(whole);
    return;
  }
  memcpy(whole, text, size);
  // Not at the start of the page: the sanitizer reads the 8 bytes before a
  // function it calls through a pointer.
  uint8_t* fnCopy = code + 64;
  gFn = (uint32_t(*)(void*))(uintptr_t)fnCopy;
  CHECK(widedec_cap_state(b, text + cap) == 0 &&
            widedec_dpb_state(b, text + dpb) == 0,
        "%s: not original at first", what);
  long sizes = 0, wrong = 0, overflows = 0, differ = 0;
  for (int patched = 0; patched < 2; patched++) {
    if (patched) {
      memcpy(text + dpb + kWidedecDpbOff, kWidedecDpbRepl, kWidedecDpbLen);
      memcpy(text + cap + kWidedecCapOff, kWidedecCapRepl, kWidedecCapLen);
      CHECK(widedec_cap_state(b, text + cap) == 1 &&
                widedec_dpb_state(b, text + dpb) == 1,
            "%s: not patched after the write", what);
    }
    memcpy(fnCopy, text + dpb - kDpbFnBefore, kDpbFnLen);
    for (uint32_t w = 64; w <= 8192; w += 8)
      for (uint32_t h = 64; h <= 4320; h += 56)
        for (uint32_t n = 1; n <= 17; n++)
          for (int deep = 0; deep < 2; deep++) {
            uint64_t want =
                deep ? up(w, 64) * up(h, 64) * 9 / 4 * (n + 1)
                     : up(w, 32) * up(h, 16) * 3 / 2 * (n + 1);
            bool same = dpb_size(w, h, n, deep) == want;
            if (patched) {
              sizes++;
              wrong += !same;
            } else if (deep && up(w, 64) * up(h, 64) * 9 * (n + 1) >> 32) {
              overflows++;
              differ += w <= 4096;
            } else
              differ += !same;
          }
    if (!patched) {
      CHECK(dpb_size(8192, 4320, 16, true) == 289931264,
            "%s: Apple's size at 8192x4320, 16 pictures: %u", what,
            dpb_size(8192, 4320, 16, true));
    } else {
      CHECK(dpb_size(8192, 4320, 16, true) == 1363673088,
            "%s: patched size at 8192x4320, 16 pictures: %u", what,
            dpb_size(8192, 4320, 16, true));
    }
  }
  CHECK(!differ, "%s: Apple's size is not what was read in IDA (%ld)", what,
        differ);
  CHECK(!wrong, "%s: %ld wrong sizes after the write", what, wrong);
  CHECK(overflows > 0, "%s: no overflow found in Apple's size", what);

  // Another byte anywhere in a find is refused.
  for (int i = 0; i < kWidedecCapFindLen; i++) {
    text[cap + i] ^= 0x10;
    CHECK(widedec_cap_state(b, text + cap) < 0, "%s: width byte %d", what, i);
    text[cap + i] ^= 0x10;
  }
  for (int i = 0; i < kWidedecDpbFindLen; i++) {
    text[dpb + i] ^= 0x10;
    CHECK(widedec_dpb_state(b, text + dpb) < 0, "%s: size byte %d", what, i);
    text[dpb + i] ^= 0x10;
  }

  memcpy(text + cap + kWidedecCapOff, b->capFind + kWidedecCapOff,
         kWidedecCapLen);
  memcpy(text + dpb + kWidedecDpbOff, b->dpbFind + kWidedecDpbOff,
         kWidedecDpbLen);
  CHECK(!memcmp(whole, text, size), "%s: undoing it left a difference", what);
  printf("%s (%s): width check +0x%zx, size +0x%zx, one each; %ld sizes right "
         "after the write, %ld overflowed before it\n",
         what, b->macos, cap, dpb, sizes, overflows);
  munmap(code, 4096);
  free(whole);
}

static void check_file(const char* path) {
  FILE* f = fopen(path, "rb");
  uint8_t* d = NULL;
  long n = 0;
  if (f && fseek(f, 0, SEEK_END) == 0 && (n = ftell(f)) > 0 &&
      fseek(f, 0, SEEK_SET) == 0 && (d = malloc((size_t)n)) &&
      fread(d, 1, (size_t)n, f) != (size_t)n) {
    free(d);
    d = NULL;
  }
  if (f) fclose(f);
  CHECK(d, "cannot read %s", path);
  if (!d) return;
  const struct mach_header_64* mh = (const void*)d;
  const struct section_64* text = macho_text(mh, (size_t)n);
  char uuidStr[40] = "?";
  const uint8_t* p = (const uint8_t*)(mh + 1);
  for (uint32_t i = 0; text && i < mh->ncmds; i++) {
    const struct load_command* c = (const void*)p;
    if (c->cmd == LC_UUID)
      uuid_unparse_upper(((const struct uuid_command*)c)->uuid, uuidStr);
    p += c->cmdsize;
  }
  const WidedecBuild* b = widedec_build(uuidStr);
  CHECK(text && text->offset + text->size <= (uint64_t)n,
        "%s: no __text of an x86_64 image", path);
  if (text && !b)
    printf("%s: build %s is not in the table, left alone\n", path, uuidStr);
  else if (text && text->offset + text->size <= (uint64_t)n)
    check_text(b, d + text->offset, text->size, uuidStr);
  free(d);
}

int main(void) {
  static const uint8_t nop[] = {0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00};
  CHECK(sizeof(nop) == kWidedecCapLen &&
            !memcmp(kWidedecCapRepl, nop, sizeof(nop)),
        "the width check's write is not the six-byte nop");
  CHECK(kWidedecCapOff + kWidedecCapLen <= kWidedecCapFindLen &&
            kWidedecDpbOff + kWidedecDpbLen <= kWidedecDpbFindLen,
        "a write does not fit in its find");
  CHECK(!widedec_build("00000000-0000-0000-0000-000000000000"),
        "an unknown UUID matched");
  CHECK(!widedec_build("C637BF67-BF58-39FE-937A-827486BE9BFB"),
        "14.8.9 and 14.8.10 were not checked and must stay off");
  static const uint8_t cmpFlag[] = {0x80, 0xbb, 0x78, 0xb3, 0x00, 0x00, 0x01},
                       cmp8192[] = {0x44, 0x3b, 0x9b, 0x24, 0xb3, 0x00, 0x00};
  size_t builds = 0;
  for (const WidedecBuild* b; (b = widedec_build_at(builds)); builds++) {
    CHECK(widedec_build(b->uuid) == b, "%s: not found by its UUID", b->macos);
    CHECK(preset_build(b->uuid), "%s: not a build the preset fix knows",
          b->macos);
    const uint8_t* jne = b->capFind + kWidedecCapOff;
    CHECK(!memcmp(b->capFind, cmpFlag, sizeof(cmpFlag)) && jne[0] == 0x0f &&
              jne[1] == 0x85 &&
              !memcmp(jne + kWidedecCapLen, cmp8192, sizeof(cmp8192)),
          "%s: the width check is not cmp, jne, cmp", b->macos);
    const uint8_t* m = b->dpbFind + kWidedecDpbOff;  // imul ecx, then the rest
    CHECK(!memcmp(m + 3, kWidedecDpbRepl, 9) &&
              !memcmp(m, kWidedecDpbRepl + 9, 3),
          "%s: the size write is not the same instructions", b->macos);
  }
  CHECK(builds == 5, "%zu builds in the table", builds);

  const char* images = getenv("WIDEDEC_IMAGES");
  if (images && *images) {
    char* list = strdup(images);
    char* last = NULL;
    for (char* path = strtok_r(list, ":", &last); path;
         path = strtok_r(NULL, ":", &last))
      check_file(path);
    free(list);
  }

  size_t cacheLen = 0;
  const uint8_t* base = _dyld_get_shared_cache_range(&cacheLen);
  uuid_t cache;
  if (!base || memcmp(base, "dyld_v1", 7) != 0 ||
      !_dyld_get_shared_cache_uuid(cache)) {
    printf("skip live check: no dyld shared cache\n");
  } else {
    uint32_t mappingOffset = 0;
    uint64_t unslidBase = 0;
    memcpy(&mappingOffset, base + 16, 4);
    memcpy(&unslidBase, base + mappingOffset, 8);
    uint64_t slide = (uint64_t)base - unslidBase;
    __block uint64_t unslid = 0;
    char uuidStr[40] = "";
    char* uuidOut = uuidStr;
    dyld_shared_cache_iterate_text(
        cache, ^(const struct dyld_shared_cache_dylib_text_info* info) {
          if (info->path && !strcmp(info->path, kPresetImage)) {
            unslid = info->loadAddressUnslid;
            uuid_unparse_upper(info->dylibUuid, uuidOut);
          }
        });
    const WidedecBuild* host = unslid ? widedec_build(uuidStr) : NULL;
    const struct section_64* text =
        host ? macho_text((const void*)(unslid + slide), 65536) : NULL;
    if (!host) {
      printf("skip live check: this Mac's driver (%s) is not in the table\n",
             unslid ? uuidStr : "none");
    } else {
      uint8_t* copy = text ? malloc(text->size) : NULL;
      CHECK(copy, "this Mac's driver has no __text");
      if (copy) {
        memcpy(copy, (const void*)(text->addr + slide), text->size);
        check_text(host, copy, text->size, "this Mac");
        free(copy);
      }
    }
  }
  printf("widedec_test: %d failures\n", fails);
  return fails ? 1 : 0;
}
