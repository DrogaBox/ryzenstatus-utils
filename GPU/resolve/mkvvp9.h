// mkvvp9.h - reads, from a Matroska or WebM file, the size of each VP9 video
// track and the profile, bit depth and chroma subsampling written in its first
// frame.
#pragma once
#include <stdint.h>

#define MKVVP9_MAX_TRACKS 8

typedef struct {
  uint64_t number;  // TrackNumber
  uint32_t width;   // PixelWidth
  uint32_t height;  // PixelHeight
  int known;     // 1 when profile, bits and subsampling below come from a frame
  int profile;   // 0..3
  int bits;      // 8, 10 or 12
  int ssx, ssy;  // chroma subsampling: 1,1 is 4:2:0
} MkvVP9Track;

typedef struct {
  int count;
  MkvVP9Track t[MKVVP9_MAX_TRACKS];
} MkvVP9Info;

// Reads the file at fd (with pread: the descriptor's offset is not moved).
// Looks at most at the first max_bytes of the file. Returns the number of VP9
// tracks found (0 when none or when the file is not Matroska), or -1 when the
// file cannot be read.
int mkvvp9_read(int fd, uint64_t max_bytes, MkvVP9Info* out);

// Parses the uncompressed header of one VP9 frame (the first frame when it is a
// superframe). Returns 1 and fills profile/bits/ss when the frame carries them
// (a key frame, an intra-only frame, or any frame of profile 0), 0 when it does
// not, -1 when it is not VP9.
int mkvvp9_frame(const uint8_t* p, uint64_t n, int* profile, int* bits,
                 int* ssx, int* ssy);
