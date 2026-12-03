// patterns.h - the pieces of DaVinci Resolve that vcnresolve.dylib relies on,
// and the search for them. Shared by the library and by resolveprobe
// (install/resolve.sh check).
#pragma once
#include <stddef.h>
#include <stdint.h>

// --- the pieces of Resolve 21.2 (x86_64) this relies on
// --------------------------------- -1 in a pattern: any byte. The VP9 decoder
// factory: (kind, clip properties) -> decoder. Its calls give the "is VP9
// hardware decoding there" check (A), the VideoToolbox decoder factory (B) and
// the software decoder factory (C); 0x84 is the offset of the "has a
// configuration record" flag.
static const int16_t PAT_FACTORY[] = {
    0x55, 0x48, 0x89, 0xe5, 0x53, 0x50, 0x83, 0xff, 0x01, 0x75,
    0x3a, 0x48, 0x89, 0xf3, 0xe8, -1,   -1,   -1,   -1,  // call A   (+14)
    0x84, 0xc0, 0x74, 0x1b, 0x80, 0xbb, 0x84, 0x00, 0x00, 0x00,
    0x01, 0x75, 0x12, 0xbf, 0x01, 0x00, 0x00, 0x00, 0x48, 0x89,
    0xde, 0xe8, -1,   -1,   -1,   -1,  // call B   (+40)
    0x48, 0x85, 0xc0, 0x75, 0x15, 0xbf, 0x01, 0x00, 0x00, 0x00,
    0x48, 0x89, 0xde, 0x48, 0x83, 0xc4, 0x08, 0x5b, 0x5d, 0xe9,
    -1,   -1,   -1,   -1,  // jmp C    (+64)
};
enum { OFF_CALL_A = 14, OFF_CALL_B = 40, OFF_JMP_C = 64 };
// The HEVC factory reads chroma format (word at 0x490: 420) and bit depth
// (dword at 0x158).
static const int16_t PAT_FORMAT[] = {0x0f, 0xb7, 0x83, 0x90, 0x04, 0x00, 0x00,
                                     0x3d, 0xa4, 0x01, 0x00, 0x00, 0x75, 0x2d,
                                     0x83, 0xbb, 0x58, 0x01, 0x00, 0x00, 0x0a};
// The VideoToolbox decoder (its properties start 8 bytes in) wants 'vpcC' at
// 0x1d8 + 8.
static const int16_t PAT_RECORD[] = {0x81, 0xbb, 0xe0, 0x01, 0x00,
                                     0x00, 0x43, 0x63, 0x70, 0x76};
// ... and reads the picture width and height at 0x40 + 8 and 0x44 + 8.
static const int16_t PAT_SIZE[] = {0x89, 0x43, 0x6c, 0x8b, 0x73, 0x48,
                                   0x8b, 0x53, 0x4c, 0x89, 0xc7, 0xe8};
enum {
  P_FLAG = 0x84,     // uint8: 1 = configuration record present
  P_WIDTH = 0x40,    // uint32
  P_HEIGHT = 0x44,   // uint32
  P_DEPTH = 0x158,   // uint32: bits per sample
  P_RECORD = 0x1d8,  // uint32: four-character code of the configuration record
  P_CHROMA = 0x490,  // uint16: 420, 422, 444
};
#define VPCC 0x76706343u

static const uint8_t* find(const uint8_t* lo, size_t n, const int16_t* pat,
                           size_t m, int* count) {
  const uint8_t* hit = NULL;
  *count = 0;
  if (n < m) return NULL;
  for (size_t i = 0; i + m <= n; i++) {
    if (lo[i] != (uint8_t)pat[0]) continue;
    size_t j = 1;
    while (j < m && (pat[j] < 0 || lo[i + j] == (uint8_t)pat[j])) j++;
    if (j == m) {
      if (!hit) hit = lo + i;
      (*count)++;
    }
  }
  return hit;
}

// Looks for all four in Resolve's x86_64 __TEXT,__text. Returns 1 when the
// factory is found exactly once and the three field patterns at least once;
// *factory is the factory's start.
static int resolve_known(const uint8_t* text, size_t size,
                         const uint8_t** factory, int counts[4]) {
#define FIND(p, c) find(text, size, p, sizeof p / sizeof p[0], &c)
  *factory = FIND(PAT_FACTORY, counts[0]);
  FIND(PAT_FORMAT, counts[1]);
  FIND(PAT_RECORD, counts[2]);
  FIND(PAT_SIZE, counts[3]);
#undef FIND
  return counts[0] == 1 && counts[1] && counts[2] && counts[3];
}
