//
//  health_logic.hpp - how many times VCNJpeg may bring the JPEG block back
//  after a picture that did not finish. No kernel parts: block_ctl.hpp drives
//  it with the clock, and tests/block_test.cpp with a made-up one.
//
//  A picture that hangs costs the program that sent it three seconds, and one
//  is usually the picture's fault. So the block is reset and goes on. Two in a
//  row, with no good picture between, rest it for a minute, in which macOS
//  decodes in software; six within ten minutes of each other end it until the
//  next restart: a card that is really broken gets no more than that.
//
#pragma once
#include <stdint.h>

namespace jhealth {

constexpr uint32_t kInRow = 2;
constexpr uint32_t kMost = 6;
constexpr uint64_t kRestMs = 60 * 1000;
constexpr uint64_t kForgetMs = 10 * 60 * 1000;  // without a failure

struct Health {
  uint32_t inRow = 0;      // failures since the last good picture
  uint32_t recent = 0;     // failures with less than kForgetMs between them
  uint64_t last = 0;       // ms of the last failure
  uint64_t restUntil = 0;  // 0: not resting
  bool ended = false;
};

inline void worked(Health& h) { h.inRow = 0; }

inline void failed(Health& h, uint64_t now) {
  if (h.recent != 0 && now - h.last >= kForgetMs) h.recent = h.inRow = 0;
  h.last = now;
  h.inRow++;
  h.recent++;
  if (h.recent >= kMost)
    h.ended = true;
  else if (h.inRow >= kInRow)
    h.restUntil = now + kRestMs;
}

// True while no picture may be sent to the block.
inline bool resting(const Health& h, uint64_t now) {
  return h.ended || now < h.restUntil;
}

}  // namespace jhealth
