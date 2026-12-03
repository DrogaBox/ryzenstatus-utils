// vcnresolve.c - lets DaVinci Resolve decode VP9 in Matroska and WebM files
// with the VideoToolbox decoder (decoders.sh) instead of its own software
// decoder.
//
// Resolve picks a decoder for a VP9 clip in one small function: the
// VideoToolbox one only when the clip carries a VP9 configuration record
// ('vpcC'), which MP4 files do and WebM files, written without the optional
// CodecPrivate, do not. Without it Resolve also leaves the clip's chroma format
// and bit depth at 0, so its VideoToolbox decoder refuses the clip and Resolve
// falls back to the software one. This library, loaded into Resolve at start,
// replaces that function with one that, for such a clip, reads the profile and
// bit depth from the first frame of the file, puts them and the 'vpcC' mark in
// the clip's properties only while the decoder is made (the decoder keeps its
// own copy; the clip is left as it was), and otherwise behaves as Resolve's
// own.
//
// It changes nothing unless every piece of Resolve it relies on is found byte
// for byte (the decoder-choice function and the three places that show where
// the fields sit), so a Resolve update it does not know leaves Resolve as
// Blackmagic shipped it. VCNRESOLVE_OFF=1 in the environment turns it off. Its
// messages: log stream --predicate 'subsystem == "com.droga.vcnresolve"'.
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <os/log.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <unistd.h>

#include "mkvvp9.h"
#include "patterns.h"

#ifndef VCNRESOLVE_VERSION
#define VCNRESOLVE_VERSION "dev"
#endif

static os_log_t lg(void) {
  static os_log_t l;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    l = os_log_create("com.droga.vcnresolve", "resolve");
  });
  return l;
}

typedef int (*hw_fn)(void);
typedef void* (*factory_fn)(int, char*);
static hw_fn g_hw;
static factory_fn g_vt, g_sw;

static void* rel32(const uint8_t* insn) {  // target of a 5-byte call/jmp
  int32_t d;
  memcpy(&d, insn + 1, 4);
  return (void*)(insn + 5 + d);
}

// --- what the file says
// ---------------------------------------------------------------
typedef struct {
  dev_t dev;
  ino_t ino;
  off_t size;
  struct timespec mtime;
  int ok;
  MkvVP9Info info;
} CacheEntry;
#define CACHE_N 32
static CacheEntry g_cache[CACHE_N];
static int g_cache_next;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static int matroska_name(const char* p) {
  size_t n = strlen(p);
  return (n > 5 && !strcasecmp(p + n - 5, ".webm")) ||
         (n > 4 && !strcasecmp(p + n - 4, ".mkv"));
}

// The VP9 tracks of the file open at fd (cached by file identity). Called with
// g_lock held.
static const MkvVP9Info* file_info(int fd) {
  struct stat st;
  if (fstat(fd, &st) || !S_ISREG(st.st_mode)) return NULL;
  for (int i = 0; i < CACHE_N; i++) {
    CacheEntry* c = &g_cache[i];
    if (c->ok && c->dev == st.st_dev && c->ino == st.st_ino &&
        c->size == st.st_size && c->mtime.tv_sec == st.st_mtimespec.tv_sec &&
        c->mtime.tv_nsec == st.st_mtimespec.tv_nsec)
      return &c->info;
  }
  CacheEntry* c = &g_cache[g_cache_next];
  g_cache_next = (g_cache_next + 1) % CACHE_N;
  memset(c, 0, sizeof *c);
  if (mkvvp9_read(fd, 64ull << 20, &c->info) < 0) return NULL;
  c->dev = st.st_dev;
  c->ino = st.st_ino;
  c->size = st.st_size;
  c->mtime = st.st_mtimespec;
  c->ok = 1;
  return &c->info;
}

static int supported(const MkvVP9Track* t) {
  return t->known && t->ssx == 1 && t->ssy == 1 &&
         ((t->profile == 0 && t->bits == 8) ||
          (t->profile == 2 && t->bits == 10));
}

// The bit depth of the VP9 clip of this size: looked up in the Matroska files
// Resolve has open. 8 or 10, or 0 when it cannot be told or a match is one the
// decoder cannot take (4:2:2, 4:4:4, 12-bit): then Resolve keeps its own
// decoder. When open files of the same size disagree, 10 (an 8-bit clip loses
// nothing in 10-bit pictures; the reverse would). Called with g_lock held.
static int clip_bits(uint32_t w, uint32_t h, char* name, size_t name_len) {
  int bits = 0, matches = 0, bad = 0;
  char path[MAXPATHLEN];
  int top = getdtablesize();
  if (top > 65536) top = 65536;
  name[0] = 0;
  for (int fd = 0; fd < top; fd++) {
    if (fcntl(fd, F_GETPATH, path) != 0 || !matroska_name(path)) continue;
    int own = open(path, O_RDONLY | O_CLOEXEC);  // not Resolve's descriptor
    if (own < 0) continue;
    const MkvVP9Info* in = file_info(own);
    close(own);
    if (!in) continue;
    for (int i = 0; i < in->count; i++) {
      const MkvVP9Track* t = &in->t[i];
      if (t->width != w || t->height != h) continue;
      matches++;
      if (!supported(t)) {
        bad = 1;
        continue;
      }
      if (t->bits > bits) bits = t->bits;
      const char* b = strrchr(path, '/');
      strlcpy(name, b ? b + 1 : path, name_len);
    }
  }
  if (bad || !matches) return 0;
  return bits;
}

// --- the replacement of Resolve's VP9 decoder factory
// ---------------------------------
static void* vp9_factory(int kind, char* p) {
  if (kind != 1) return NULL;
  if (!g_hw()) return g_sw(1, p);
  if ((uint8_t)p[P_FLAG] ==
      1) {  // a clip with its configuration record: as Resolve does
    void* d = g_vt(1, p);
    return d ? d : g_sw(1, p);
  }
  uint32_t w, h;
  memcpy(&w, p + P_WIDTH, 4);
  memcpy(&h, p + P_HEIGHT, 4);
  pthread_mutex_lock(&g_lock);
  char name[256];
  int bits = clip_bits(w, h, name, sizeof name);
  void* d = NULL;
  if (bits) {
    uint8_t flag = (uint8_t)p[P_FLAG];
    uint32_t depth, record;
    uint16_t chroma;
    memcpy(&depth, p + P_DEPTH, 4);
    memcpy(&record, p + P_RECORD, 4);
    memcpy(&chroma, p + P_CHROMA, 2);
    uint32_t nd = (uint32_t)bits, nr = VPCC;
    uint16_t nc = 420;
    p[P_FLAG] = 1;
    memcpy(p + P_DEPTH, &nd, 4);
    memcpy(p + P_RECORD, &nr, 4);
    memcpy(p + P_CHROMA, &nc, 2);
    d = g_vt(1, p);  // the decoder copies the properties
    // Put back what Resolve had, unless something changed a field meanwhile.
    if ((uint8_t)p[P_FLAG] == 1) p[P_FLAG] = (char)flag;
    uint32_t cur;
    memcpy(&cur, p + P_DEPTH, 4);
    if (cur == nd) memcpy(p + P_DEPTH, &depth, 4);
    memcpy(&cur, p + P_RECORD, 4);
    if (cur == nr) memcpy(p + P_RECORD, &record, 4);
    uint16_t c16;
    memcpy(&c16, p + P_CHROMA, 2);
    if (c16 == nc) memcpy(p + P_CHROMA, &chroma, 2);
  }
  pthread_mutex_unlock(&g_lock);
  if (d) {
    os_log(lg(), "VP9 %ux%u %d-bit (%{public}s): VideoToolbox decoder", w, h,
           bits, name);
    return d;
  }
  os_log(lg(), "VP9 %ux%u: Resolve's own decoder (%{public}s)", w, h,
         bits ? "the VideoToolbox decoder refused the clip"
              : "profile and bit depth not found in an open Matroska file");
  return g_sw(1, p);
}

static int write_code(uint8_t* at, const void* bytes, size_t n) {
  mach_vm_address_t page =
      (mach_vm_address_t)((uintptr_t)at & ~(uintptr_t)PAGE_MASK);
  mach_vm_size_t len =
      ((uintptr_t)at + n - page + PAGE_MASK) & ~(mach_vm_size_t)PAGE_MASK;
  if (mach_vm_protect(mach_task_self(), page, len, 0,
                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) !=
      KERN_SUCCESS)
    return 0;
  memcpy(at, bytes, n);
  mach_vm_protect(mach_task_self(), page, len, 0,
                  VM_PROT_READ | VM_PROT_EXECUTE);
  return 1;
}

__attribute__((constructor)) static void vcnresolve_start(void) {
  if (getenv("VCNRESOLVE_OFF")) return;
  const struct mach_header_64* mh = NULL;
  const char* exe = NULL;
  for (uint32_t i = 0; i < _dyld_image_count(); i++) {
    const struct mach_header* h = _dyld_get_image_header(i);
    if (h && h->filetype == MH_EXECUTE) {
      mh = (const struct mach_header_64*)h;
      exe = _dyld_get_image_name(i);
      break;
    }
  }
  static const char want[] = ".app/Contents/MacOS/Resolve";
  size_t n = exe ? strlen(exe) : 0;
  if (!mh || n < sizeof want || strcmp(exe + n - (sizeof want - 1), want) != 0)
    return;
  unsigned long size = 0;
  const uint8_t* text = getsectiondata(mh, "__TEXT", "__text", &size);
  if (!text || !size) return;
  const uint8_t* f;
  int c[4];
  if (!resolve_known(text, size, &f, c)) {
    os_log(
        lg(),
        "vcnresolve %{public}s: this Resolve is not one it knows (factory %d, "
        "fields %d %d %d); Resolve left unchanged",
        VCNRESOLVE_VERSION, c[0], c[1], c[2], c[3]);
    return;
  }
  g_hw = (hw_fn)rel32(f + OFF_CALL_A);
  g_vt = (factory_fn)rel32(f + OFF_CALL_B);
  g_sw = (factory_fn)rel32(f + OFF_JMP_C);
  uint8_t jmp[12] = {0x48, 0xb8};  // movabs rax, vp9_factory; jmp rax
  void* target = (void*)vp9_factory;
  memcpy(jmp + 2, &target, 8);
  jmp[10] = 0xff;
  jmp[11] = 0xe0;
  if (!write_code((uint8_t*)f, jmp, sizeof jmp)) {
    os_log(
        lg(),
        "vcnresolve %{public}s: could not change Resolve's code; Resolve left "
        "unchanged",
        VCNRESOLVE_VERSION);
    return;
  }
  os_log(lg(),
         "vcnresolve %{public}s: VP9 in Matroska and WebM goes to VideoToolbox",
         VCNRESOLVE_VERSION);
}
