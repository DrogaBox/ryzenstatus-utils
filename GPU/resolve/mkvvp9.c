// mkvvp9.c - see mkvvp9.h. Reads only what it needs: the Tracks element and the
// first blocks of the clusters, with pread, within the first max_bytes of the
// file.
#include "mkvvp9.h"

#include <string.h>
#include <sys/types.h>
#include <unistd.h>

enum {
  ID_EBML = 0x1A45DFA3,
  ID_SEGMENT = 0x18538067,
  ID_TRACKS = 0x1654AE6B,
  ID_TRACKENTRY = 0xAE,
  ID_TRACKNUMBER = 0xD7,
  ID_CODECID = 0x86,
  ID_VIDEO = 0xE0,
  ID_PIXELWIDTH = 0xB0,
  ID_PIXELHEIGHT = 0xBA,
  ID_CLUSTER = 0x1F43B675,
  ID_SIMPLEBLOCK = 0xA3,
  ID_BLOCKGROUP = 0xA0,
  ID_BLOCK = 0xA1,
};

typedef struct {
  int fd;
  uint64_t limit;  // nothing at or after this offset is read
} Rd;

static int rd(const Rd* r, uint64_t pos, void* buf, uint64_t n) {
  if (pos > r->limit || n > r->limit - pos) return 0;
  ssize_t k = pread(r->fd, buf, (size_t)n, (off_t)pos);
  return k == (ssize_t)n;
}

// A variable-length integer. keep_marker: an element ID (the length bits stay,
// at most 4 bytes); otherwise a size, whose all-ones value means "unknown"
// (*unknown = 1).
static int vint(const Rd* r, uint64_t* pos, uint64_t* val, int keep_marker,
                int* unknown) {
  uint8_t b[8];
  if (!rd(r, *pos, b, 1)) return 0;
  int len = 1;
  uint8_t m = 0x80;
  while (len <= 8 && !(b[0] & m)) {
    m >>= 1;
    len++;
  }
  if (len > (keep_marker ? 4 : 8)) return 0;
  if (len > 1 && !rd(r, *pos + 1, b + 1, (uint64_t)len - 1)) return 0;
  uint64_t v = keep_marker ? b[0] : (uint64_t)(b[0] & (m - 1));
  int ones = (b[0] & (m - 1)) == (m - 1);
  for (int i = 1; i < len; i++) {
    v = (v << 8) | b[i];
    if (b[i] != 0xff) ones = 0;
  }
  *pos += (uint64_t)len;
  *val = v;
  if (unknown) *unknown = !keep_marker && ones;
  return 1;
}

typedef struct {
  uint64_t id, start, size, end;  // start: first byte of the data
  int unknown;
} El;

static int element(const Rd* r, uint64_t pos, uint64_t parent_end, El* e) {
  uint64_t p = pos;
  if (!vint(r, &p, &e->id, 1, NULL)) return 0;
  if (!vint(r, &p, &e->size, 0, &e->unknown)) return 0;
  e->start = p;
  if (e->unknown) {
    e->end = parent_end;
  } else {
    if (e->size > parent_end || p > parent_end - e->size)
      return 0;  // overruns its parent
    e->end = p + e->size;
  }
  return 1;
}

static int read_uint(const Rd* r, const El* e, uint64_t* v) {
  uint8_t b[8];
  if (e->unknown || e->size == 0 || e->size > 8 || !rd(r, e->start, b, e->size))
    return 0;
  uint64_t x = 0;
  for (uint64_t i = 0; i < e->size; i++) x = (x << 8) | b[i];
  *v = x;
  return 1;
}

static void parse_track(const Rd* r, const El* te, MkvVP9Info* out) {
  MkvVP9Track t;
  memset(&t, 0, sizeof t);
  int vp9 = 0;
  for (uint64_t p = te->start; p < te->end;) {
    El e;
    if (!element(r, p, te->end, &e) || e.unknown) return;
    if (e.id == ID_TRACKNUMBER) {
      read_uint(r, &e, &t.number);
    } else if (e.id == ID_CODECID) {
      char s[16] = {0};
      if (e.size == 5 && rd(r, e.start, s, 5) && !memcmp(s, "V_VP9", 5))
        vp9 = 1;
    } else if (e.id == ID_VIDEO) {
      for (uint64_t q = e.start; q < e.end;) {
        El v;
        uint64_t x;
        if (!element(r, q, e.end, &v) || v.unknown) break;
        if (v.id == ID_PIXELWIDTH && read_uint(r, &v, &x) && x <= 65536)
          t.width = (uint32_t)x;
        if (v.id == ID_PIXELHEIGHT && read_uint(r, &v, &x) && x <= 65536)
          t.height = (uint32_t)x;
        q = v.end;
      }
    }
    p = e.end;
  }
  if (vp9 && t.number && out->count < MKVVP9_MAX_TRACKS)
    out->t[out->count++] = t;
}

static void parse_tracks(const Rd* r, const El* tracks, MkvVP9Info* out) {
  for (uint64_t p = tracks->start; p < tracks->end;) {
    El e;
    if (!element(r, p, tracks->end, &e) || e.unknown) return;
    if (e.id == ID_TRACKENTRY) parse_track(r, &e, out);
    p = e.end;
  }
}

static int all_known(const MkvVP9Info* out) {
  for (int i = 0; i < out->count; i++)
    if (!out->t[i].known) return 0;
  return out->count > 0;
}

// One Block or SimpleBlock: the track number, 2 bytes of timecode, the flags,
// then the frame (laced blocks are skipped: VP9 is not laced in practice).
static void parse_block(const Rd* r, const El* b, MkvVP9Info* out) {
  uint64_t p = b->start, track;
  if (!vint(r, &p, &track, 0, NULL)) return;
  uint8_t hdr[3];
  if (p + 3 > b->end || !rd(r, p, hdr, 3)) return;
  p += 3;
  if (hdr[2] & 0x06) return;
  for (int i = 0; i < out->count; i++) {
    MkvVP9Track* t = &out->t[i];
    if (t->number != track || t->known) continue;
    uint8_t f[16];
    uint64_t n = b->end - p < sizeof f ? b->end - p : sizeof f;
    if (n == 0 || !rd(r, p, f, n)) return;
    int pr, bits, sx, sy;
    if (mkvvp9_frame(f, n, &pr, &bits, &sx, &sy) == 1) {
      t->known = 1;
      t->profile = pr;
      t->bits = bits;
      t->ssx = sx;
      t->ssy = sy;
    }
    return;
  }
}

static int level1(uint64_t id) {
  switch (id) {
    case ID_CLUSTER:
    case 0x1C53BB6B:
    case 0x1254C367:
    case 0x1941A469:
    case 0x1043A770:
    case 0x114D9B74:
    case 0x1549A966:
    case ID_TRACKS:
      return 1;
  }
  return 0;
}

// The blocks of one cluster. Returns where the next level-1 element starts (for
// a cluster of unknown size, the first level-1 element found inside it).
static uint64_t parse_cluster(const Rd* r, const El* c, MkvVP9Info* out) {
  uint64_t p = c->start;
  while (p < c->end && !all_known(out)) {
    El e;
    if (!element(r, p, c->end, &e)) return c->end;
    if (c->unknown && level1(e.id)) return p;
    if (e.id == ID_SIMPLEBLOCK && !e.unknown) {
      parse_block(r, &e, out);
    } else if (e.id == ID_BLOCKGROUP && !e.unknown) {
      for (uint64_t q = e.start; q < e.end;) {
        El g;
        if (!element(r, q, e.end, &g) || g.unknown) break;
        if (g.id == ID_BLOCK) parse_block(r, &g, out);
        q = g.end;
      }
    }
    if (e.unknown) return c->end;
    p = e.end;
  }
  return c->end;
}

int mkvvp9_read(int fd, uint64_t max_bytes, MkvVP9Info* out) {
  memset(out, 0, sizeof *out);
  off_t sz = lseek(fd, 0, SEEK_END);  // the size only: reads below use pread
  if (sz < 0) return -1;
  Rd r = {fd, (uint64_t)sz < max_bytes ? (uint64_t)sz : max_bytes};
  El e;
  if (!element(&r, 0, r.limit, &e) || e.id != ID_EBML || e.unknown) return 0;
  uint64_t p = e.end;
  while (p < r.limit) {
    if (!element(&r, p, r.limit, &e)) return out->count;
    if (e.id == ID_SEGMENT) break;
    if (e.unknown) return 0;
    p = e.end;
  }
  if (e.id != ID_SEGMENT) return 0;
  El seg = e;
  int clusters = 0;
  for (p = seg.start; p < seg.end;) {
    if (!element(&r, p, seg.end, &e)) break;
    if (e.id == ID_TRACKS && !e.unknown) {
      parse_tracks(&r, &e, out);
      if (out->count == 0) return 0;  // no VP9 track: nothing more to read
      p = e.end;
    } else if (e.id == ID_CLUSTER) {
      p = parse_cluster(&r, &e, out);
      if (all_known(out) || ++clusters >= 64) break;
    } else {
      if (e.unknown) break;
      p = e.end;
    }
  }
  return out->count;
}

typedef struct {
  const uint8_t* p;
  uint64_t n, bit;
} Bits;

static int getb(Bits* b, int count, int* v) {
  int x = 0;
  for (int i = 0; i < count; i++) {
    if (b->bit >= b->n * 8) return 0;
    x = (x << 1) | ((b->p[b->bit >> 3] >> (7 - (b->bit & 7))) & 1);
    b->bit++;
  }
  *v = x;
  return 1;
}

// color_config() of the VP9 specification (section 6.2.2).
static int color_config(Bits* b, int profile, int* bits, int* ssx, int* ssy) {
  int v, cs;
  *bits = 8;
  if (profile >= 2) {
    if (!getb(b, 1, &v)) return 0;
    *bits = v ? 12 : 10;
  }
  if (!getb(b, 3, &cs)) return 0;
  if (cs != 7) {                    // not sRGB
    if (!getb(b, 1, &v)) return 0;  // color_range
    if (profile == 1 || profile == 3) {
      if (!getb(b, 1, ssx) || !getb(b, 1, ssy) || !getb(b, 1, &v)) return 0;
    } else {
      *ssx = *ssy = 1;
    }
  } else {
    *ssx = *ssy = 0;
    if (profile == 1 || profile == 3) {
      if (!getb(b, 1, &v)) return 0;
    } else {
      return 0;  // sRGB needs 4:4:4, which profiles 0 and 2 cannot carry
    }
  }
  return 1;
}

static int sync_code(Bits* b) {
  int a, c, d;
  return getb(b, 8, &a) && getb(b, 8, &c) && getb(b, 8, &d) && a == 0x49 &&
         c == 0x83 && d == 0x42;
}

int mkvvp9_frame(const uint8_t* p, uint64_t n, int* profile, int* bits,
                 int* ssx, int* ssy) {
  Bits b = {p, n, 0};
  int marker, lo, hi, v, show_existing, type, show, err_res;
  if (!getb(&b, 2, &marker) || marker != 2) return -1;
  if (!getb(&b, 1, &lo) || !getb(&b, 1, &hi)) return -1;
  int pr = (hi << 1) | lo;
  if (pr == 3 && (!getb(&b, 1, &v) || v != 0)) return -1;
  if (!getb(&b, 1, &show_existing)) return -1;
  if (show_existing) return 0;
  if (!getb(&b, 1, &type) || !getb(&b, 1, &show) || !getb(&b, 1, &err_res))
    return -1;
  *profile = pr;
  if (type == 0) {  // key frame
    if (!sync_code(&b)) return -1;
    return color_config(&b, pr, bits, ssx, ssy) ? 1 : -1;
  }
  int intra_only = 0;
  if (!show && !getb(&b, 1, &intra_only)) return -1;
  if (!err_res && !getb(&b, 2, &v)) return -1;  // reset_frame_context
  if (intra_only) {
    if (!sync_code(&b)) return -1;
    if (pr > 0) return color_config(&b, pr, bits, ssx, ssy) ? 1 : -1;
  }
  if (pr == 0) {  // profile 0 is always 8-bit 4:2:0
    *bits = 8;
    *ssx = *ssy = 1;
    return 1;
  }
  return 0;
}
