//
//  code_check.hpp - tells whether the driver in memory is the code a kext was
//  written for. VCNJpeg and VCNEncodeFloor call and hook functions of Apple's
//  AMD driver and read its objects; they may only do so while those functions
//  are the ones that were studied. No kernel call in here: the kexts use it at
//  load, and tests/code_check_test.cpp and check_build.cpp on the host.
//
//  What is compared is the code itself, not the macOS build it came in. For
//  every function of the table (made by gen_table.py from the systems that were
//  read) the bytes from its first to its last instruction are hashed, with the
//  four-byte addresses the linker filled in (calls and references to data) read
//  as zero: they change when anything around the function moves. Where such an
//  address leads to another function of the table, or to a small table of
//  constants that matters, that is checked too. So an update of macOS that
//  leaves these functions alone changes nothing here, and one that touches a
//  single instruction of them is refused.
//
//  A function that has more than one accepted form (it was read in two shapes)
//  has them all in the table. A library whose symbols were stripped (macOS 14)
//  is searched for the same code. A function has to be there exactly once, or
//  be called by one that is.
//
#pragma once
#include <mach-o/loader.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace codecheck {

constexpr uint8_t kElsewhere = 0xff;  // the address leads out of the table
constexpr size_t kMaxFunctions = 96;
// push rbp; mov rbp, rsp: the search only looks where a function may start. The
// few that start otherwise are found through the calls of the others.
constexpr uint8_t kStart[]{0x55, 0x48, 0x89, 0xe5};
constexpr size_t kPrefix = 16;

struct Hole {
  uint16_t at;  // offset of a four-byte address in the function
  uint8_t to;   // the function of the table it leads to, or kElsewhere
};
struct Form {
  uint64_t hash;    // of the whole function, holes read as zero
  uint32_t prefix;  // of its first prefixLength bytes
  uint16_t length;
  uint16_t prefixLength;  // kPrefix, or less when a hole or the end comes first
  uint16_t firstHole;
  uint16_t holes;
};
struct Function {
  const char* symbol;
  uint16_t firstForm;
  uint16_t forms;
};
// Constants the code reads: found through a hole of a function, not by symbol.
struct Data {
  const char* symbol;
  uint64_t hash;
  uint16_t length;
  uint16_t hole;
  uint8_t from;
};
struct Table {
  const char* image;
  const Function* functions;
  size_t count;
  const Form* forms;
  const Hole* holes;
  const Data* data;
  size_t dataCount;
};
struct Range {
  const uint8_t* begin = nullptr;
  size_t size = 0;
  bool holds(const uint8_t* p, size_t n) const {
    return p >= begin && n <= size &&
           static_cast<size_t>(p - begin) <= size - n;
  }
};
// What did not match; symbol is null when all did.
struct Fault {
  const char* symbol = nullptr;
  const char* why = "";
  bool ok() const { return symbol == nullptr; }
};

constexpr uint64_t kSeed = 0xcbf29ce484222325ull;
inline uint64_t mix(uint64_t h, uint8_t b) {  // FNV-1a
  return (h ^ b) * 0x100000001b3ull;
}
inline uint64_t hashOf(const uint8_t* p, size_t n, const Hole* holes,
                       size_t holeCount) {
  uint64_t h = kSeed;
  size_t next = 0;
  for (size_t i = 0; i < n; i++) {
    while (next < holeCount && i >= holes[next].at + 4u) next++;
    bool hole = next < holeCount && i >= holes[next].at;
    h = mix(h, hole ? 0 : p[i]);
  }
  return h;
}
inline uint32_t prefixOf(const uint8_t* p, size_t n) {
  uint64_t h = kSeed;
  for (size_t i = 0; i < n; i++) h = mix(h, p[i]);
  return static_cast<uint32_t>(h ^ (h >> 32));
}
inline const uint8_t* follow(const uint8_t* hole) {
  int32_t rel;
  memcpy(&rel, hole, sizeof(rel));
  return reinterpret_cast<const uint8_t*>(
      reinterpret_cast<uintptr_t>(hole) + 4 +
      static_cast<uintptr_t>(static_cast<intptr_t>(rel)));
}

// The accepted form the code at `p` has, or null.
inline const Form* formAt(const Table& t, size_t fn, const Range& image,
                          const uint8_t* p) {
  for (size_t i = 0; i < t.functions[fn].forms; i++) {
    const Form& f = t.forms[t.functions[fn].firstForm + i];
    if (image.holds(p, f.length) &&
        hashOf(p, f.length, t.holes + f.firstHole, f.holes) == f.hash)
      return &f;
  }
  return nullptr;
}

// Checks every function of the table at the addresses found for it, where its
// calls to the others lead, and the constants.
inline Fault check(const Table& t, const Range& image,
                   const uint8_t* const* found) {
  for (size_t i = 0; i < t.count; i++) {
    const char* name = t.functions[i].symbol;
    if (found[i] == nullptr) return {name, "not found"};
    if (formAt(t, i, image, found[i]) == nullptr)
      return {name, "is not the code this version was made for"};
  }
  for (size_t i = 0; i < t.count; i++) {
    const Form* f = formAt(t, i, image, found[i]);
    for (size_t h = 0; h < f->holes; h++) {
      const Hole& hole = t.holes[f->firstHole + h];
      if (hole.to != kElsewhere && follow(found[i] + hole.at) != found[hole.to])
        return {t.functions[i].symbol, "calls another function than it did"};
    }
  }
  for (size_t i = 0; i < t.dataCount; i++) {
    const Data& d = t.data[i];
    const uint8_t* p = follow(found[d.from] + d.hole);
    if (!image.holds(p, d.length)) return {d.symbol, "out of the image"};
    if (hashOf(p, d.length, nullptr, 0) != d.hash)
      return {d.symbol, "holds other values"};
  }
  return {};
}

// Finds every function of the table by its code alone, in a library without
// symbols. One that is not there, or that cannot be told from another copy,
// stays null.
inline void search(const Table& t, const Range& text, const uint8_t** found) {
  bool twice[kMaxFunctions]{};
  for (size_t i = 0; i < t.count; i++) found[i] = nullptr;
  if (t.count > kMaxFunctions || text.size < kPrefix) return;
  for (size_t at = 0; at + kPrefix <= text.size; at++) {
    const uint8_t* p = text.begin + at;
    if (p[0] != kStart[0] || memcmp(p, kStart, sizeof(kStart)) != 0) continue;
    uint32_t whole = prefixOf(p, kPrefix);
    for (size_t i = 0; i < t.count; i++) {
      bool maybe = false;
      for (size_t k = 0; k < t.functions[i].forms && !maybe; k++) {
        const Form& f = t.forms[t.functions[i].firstForm + k];
        maybe =
            f.prefix ==
            (f.prefixLength == kPrefix ? whole : prefixOf(p, f.prefixLength));
      }
      if (!maybe || formAt(t, i, text, p) == nullptr) continue;
      if (found[i] != nullptr) twice[i] = true;
      found[i] = p;
    }
  }
  for (size_t i = 0; i < t.count; i++)
    if (twice[i]) found[i] = nullptr;
  for (bool more = true; more;) {
    more = false;
    for (size_t i = 0; i < t.count; i++) {
      const Form* f =
          found[i] != nullptr ? formAt(t, i, text, found[i]) : nullptr;
      for (size_t h = 0; f != nullptr && h < f->holes; h++) {
        const Hole& hole = t.holes[f->firstHole + h];
        if (hole.to == kElsewhere || found[hole.to] != nullptr) continue;
        const uint8_t* p = follow(found[i] + hole.at);
        if (formAt(t, hole.to, text, p) == nullptr) continue;
        found[hole.to] = p;
        more = true;
      }
    }
  }
}

// The code of the Mach-O image loaded at `header`: its __text section.
inline Range textOf(const Range& image) {
  if (image.size < sizeof(mach_header_64)) return {};
  auto mh = reinterpret_cast<const mach_header_64*>(image.begin);
  if (mh->magic != MH_MAGIC_64 ||
      mh->sizeofcmds > image.size - sizeof(mach_header_64))
    return {};
  const uint8_t* p = image.begin + sizeof(mach_header_64);
  const uint8_t* end = p + mh->sizeofcmds;
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    load_command lc;
    if (static_cast<size_t>(end - p) < sizeof(lc)) return {};
    memcpy(&lc, p, sizeof(lc));
    if (lc.cmdsize < sizeof(lc) || lc.cmdsize > static_cast<size_t>(end - p))
      return {};
    segment_command_64 seg;
    if (lc.cmd == LC_SEGMENT_64 && lc.cmdsize >= sizeof(seg)) {
      memcpy(&seg, p, sizeof(seg));
      if (strncmp(seg.segname, "__TEXT", sizeof(seg.segname)) == 0) {
        if (seg.nsects > (lc.cmdsize - sizeof(seg)) / sizeof(section_64))
          return {};
        for (uint32_t s = 0; s < seg.nsects; s++) {
          section_64 sec;
          memcpy(&sec, p + sizeof(seg) + s * sizeof(sec), sizeof(sec));
          if (strncmp(sec.sectname, "__text", sizeof(sec.sectname)) != 0)
            continue;
          // the image starts with its header, at the start of __TEXT
          uint64_t off = sec.addr - seg.vmaddr;
          if (off > image.size || sec.size > image.size - off) return {};
          return {image.begin + off, static_cast<size_t>(sec.size)};
        }
      }
    }
    p += lc.cmdsize;
  }
  return {};
}

}  // namespace codecheck
