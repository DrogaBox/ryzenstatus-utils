// mkv_test.c - tests of mkvvp9.c.
//   mkv_test                       the frame-header cases (built in)
//   mkv_test FILE TRACKS [W H PROFILE BITS SSX SSY]...
//                                  reads FILE and compares: TRACKS VP9 tracks,
//                                  then for each its size and what its first
//                                  frame says (PROFILE -1: unknown)
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "mkvvp9.h"

static int fails;
#define CHECK(c, ...)                             \
  do {                                            \
    if (!(c)) {                                   \
      printf("FAIL %s:%d: ", __FILE__, __LINE__); \
      printf(__VA_ARGS__);                        \
      printf("\n");                               \
      fails++;                                    \
    }                                             \
  } while (0)

typedef struct {
  uint8_t b[32];
  int bit;
} W;
static void put(W* w, int n, int v) {
  for (int i = n - 1; i >= 0; i--, w->bit++)
    if ((v >> i) & 1) w->b[w->bit >> 3] |= (uint8_t)(0x80 >> (w->bit & 7));
}

// A key frame header up to the end of color_config.
static W key(int profile, int tenbit_or_12, int cs, int ssx, int ssy) {
  W w = {{0}, 0};
  put(&w, 2, 2);
  put(&w, 1, profile & 1);
  put(&w, 1, profile >> 1);
  if (profile == 3) put(&w, 1, 0);
  put(&w, 1, 0);  // show_existing_frame
  put(&w, 1, 0);  // key frame
  put(&w, 1, 1);  // show_frame
  put(&w, 1, 0);  // error_resilient_mode
  put(&w, 8, 0x49);
  put(&w, 8, 0x83);
  put(&w, 8, 0x42);
  if (profile >= 2) put(&w, 1, tenbit_or_12);
  put(&w, 3, cs);
  if (cs != 7) {
    put(&w, 1, 0);
    if (profile == 1 || profile == 3) {
      put(&w, 1, ssx);
      put(&w, 1, ssy);
      put(&w, 1, 0);
    }
  } else if (profile == 1 || profile == 3) {
    put(&w, 1, 0);
  }
  return w;
}

static void frame_cases(void) {
  int pr, bits, sx, sy;
  W w = key(0, 0, 1, 0, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == 1 && pr == 0 &&
            bits == 8 && sx == 1 && sy == 1,
        "profile 0 key frame: %d %d %d %d", pr, bits, sx, sy);
  w = key(2, 0, 2, 0, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == 1 && pr == 2 &&
            bits == 10 && sx == 1 && sy == 1,
        "profile 2 10-bit: %d %d %d %d", pr, bits, sx, sy);
  w = key(2, 1, 2, 0, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == 1 && bits == 12,
        "profile 2 12-bit: %d", bits);
  w = key(1, 0, 1, 0, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == 1 && pr == 1 &&
            bits == 8 && sx == 0 && sy == 0,
        "profile 1 4:4:4: %d %d %d %d", pr, bits, sx, sy);
  w = key(3, 1, 1, 1, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == 1 && pr == 3 &&
            bits == 12 && sx == 1 && sy == 0,
        "profile 3 12-bit 4:2:2: %d %d %d %d", pr, bits, sx, sy);
  w = key(1, 0, 7, 0, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == 1 && sx == 0 &&
            sy == 0,
        "profile 1 sRGB");
  w = key(0, 0, 7, 0, 0);
  CHECK(mkvvp9_frame(w.b, sizeof w.b, &pr, &bits, &sx, &sy) == -1,
        "profile 0 sRGB is invalid");
  // a key frame cut short: the header is incomplete
  w = key(2, 0, 2, 0, 0);
  CHECK(mkvvp9_frame(w.b, 3, &pr, &bits, &sx, &sy) == -1, "short key frame");
  // not VP9: frame marker 0
  uint8_t junk[8] = {0x12, 0x34};
  CHECK(mkvvp9_frame(junk, sizeof junk, &pr, &bits, &sx, &sy) == -1,
        "frame marker");
  // show_existing_frame: says nothing
  W s = {{0}, 0};
  put(&s, 2, 2);
  put(&s, 2, 0);
  put(&s, 1, 1);
  put(&s, 3, 0);
  CHECK(mkvvp9_frame(s.b, sizeof s.b, &pr, &bits, &sx, &sy) == 0,
        "show existing frame");
  // an inter frame of profile 0 is 8-bit 4:2:0; of profile 2 it does not say
  W i0 = {{0}, 0};
  put(&i0, 2, 2);
  put(&i0, 2, 0);
  put(&i0, 4, 0x6);  // show_existing 0, inter, shown, not error resilient
  CHECK(mkvvp9_frame(i0.b, sizeof i0.b, &pr, &bits, &sx, &sy) == 1 && bits == 8,
        "profile 0 inter frame");
  W i2 = {{0}, 0};
  put(&i2, 2, 2);
  put(&i2, 1, 0);
  put(&i2, 1, 1);
  put(&i2, 4, 0x6);
  CHECK(mkvvp9_frame(i2.b, sizeof i2.b, &pr, &bits, &sx, &sy) == 0,
        "profile 2 inter frame");
}

int main(int argc, char** argv) {
  if (argc == 1) {
    frame_cases();
    printf(fails ? "mkv_test: %d failed\n" : "mkv_test: frame cases ok\n",
           fails);
    return fails != 0;
  }
  int fd = open(argv[1], O_RDONLY);
  if (fd < 0) return printf("FAIL cannot open %s\n", argv[1]), 1;
  MkvVP9Info in;
  int n = mkvvp9_read(fd, 64ull << 20, &in);
  close(fd);
  int want = atoi(argv[2]);
  CHECK(n == want, "%s: %d VP9 tracks, want %d", argv[1], n, want);
  for (int i = 0; i < n && 3 + i * 6 + 5 < argc; i++) {
    char** a = argv + 3 + i * 6;
    const MkvVP9Track* t = &in.t[i];
    int pr = atoi(a[2]);
    CHECK(t->width == (uint32_t)atoi(a[0]) && t->height == (uint32_t)atoi(a[1]),
          "%s track %d: %ux%u", argv[1], i, t->width, t->height);
    if (pr < 0) {
      CHECK(!t->known, "%s track %d: should be unknown", argv[1], i);
    } else {
      CHECK(t->known && t->profile == pr && t->bits == atoi(a[3]) &&
                t->ssx == atoi(a[4]) && t->ssy == atoi(a[5]),
            "%s track %d: known %d profile %d bits %d ss %d,%d", argv[1], i,
            t->known, t->profile, t->bits, t->ssx, t->ssy);
    }
  }
  if (!fails)
    printf("mkv_test: %s ok\n",
           strrchr(argv[1], '/') ? strrchr(argv[1], '/') + 1 : argv[1]);
  return fails != 0;
}
