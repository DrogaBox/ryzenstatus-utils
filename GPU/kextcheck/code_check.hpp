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
//  Another Lilu plug-in may have routed a function of the table before this one
//  looks: nothing fixes the order plug-ins run in. A route only writes a jump
//  over the first 5, 6 or 14 bytes, so a function that starts with a jump out
//  of the driver is compared from the end of that jump on, and still counts as
//  the known one. In a library without symbols a routed function is only found
//  if another one of the table calls it.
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
// What Lilu writes at the start of a function it routes: jmp rel32; jmp through
// an address kept in the image; jmp to the address that follows.
constexpr size_t kJumpShort = 5, kJumpSlot = 6, kJumpLong = 14;
constexpr size_t kJumps[]{kJumpShort, kJumpSlot, kJumpLong};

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
  uint64_t after[3];  // the hash as it stands after the bytes of each kJumps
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
  const uint8_t* routes;  // the functions the kext routes itself
  size_t routeCount;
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
  bool shared = false;  // Apple's code is right, another plug-in is in the way
  bool ok() const { return symbol == nullptr; }
};
// The state a kext shows when it stays off: a sentence for a person first, then
// the library and the function for whoever has to look into it.
inline const char* plain(const Fault& f) {
  return f.shared ? "off: another plug-in is using the same part of Apple's "
                    "AMD driver"
                  : "off: Apple's AMD driver changed and this version does not "
                    "know the new one";
}

constexpr uint64_t kSeed = 0xcbf29ce484222325ull;
inline uint64_t mix(uint64_t h, uint8_t b) {  // FNV-1a
  return (h ^ b) * 0x100000001b3ull;
}
inline uint64_t hashOf(const uint8_t* p, size_t n, const Hole* holes,
                       size_t holeCount, size_t from = 0, uint64_t h = kSeed) {
  size_t next = 0;
  for (size_t i = from; i < n; i++) {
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

// Bytes of the jump another plug-in wrote at the start of a function, 0 when
// there is none. Only a jump that leaves the driver is one: a jump inside it
// is Apple's.
inline size_t routedBy(const Range& image, const uint8_t* p) {
  if (!image.holds(p, kJumpLong)) return 0;
  size_t size = 0;
  uint64_t to = 0;
  if (p[0] == 0xe9) {
    size = kJumpShort;
    to = reinterpret_cast<uintptr_t>(follow(p + 1));
  } else if (p[0] == 0xff && p[1] == 0x25) {
    const uint8_t* at = follow(p + 2);
    size = at == p + kJumpSlot ? kJumpLong : kJumpSlot;
    if (!image.holds(at, sizeof(to))) return 0;
    memcpy(&to, at, sizeof(to));
  }
  auto first = reinterpret_cast<uintptr_t>(image.begin);
  return size != 0 && (to < first || to - first >= image.size) ? size : 0;
}

// The accepted form the code at `p` has, or null.
inline const Form* formAt(const Table& t, size_t fn, const Range& image,
                          const uint8_t* p) {
  for (size_t i = 0; i < t.functions[fn].forms; i++) {
    const Form& f = t.forms[t.functions[fn].firstForm + i];
    if (!image.holds(p, f.length)) continue;
    const Hole* holes = t.holes + f.firstHole;
    if (hashOf(p, f.length, holes, f.holes) == f.hash) return &f;
    size_t jump = routedBy(image, p);
    for (size_t k = 0; k < 3; k++)
      if (jump == kJumps[k] && jump <= f.length &&
          hashOf(p, f.length, holes, f.holes, jump, f.after[k]) == f.hash)
        return &f;
  }
  return nullptr;
}

// Whether Lilu can route the function at `p` as well. It chains to a plug-in
// that routed it before, but stops the Mac when that one wrote a short jump;
// and without symbols (routeFunction) also on a jump through a slot.
inline bool canRoute(const Range& image, const uint8_t* p, bool stripped) {
  size_t jump = routedBy(image, p);
  return jump == 0 || jump == kJumpLong || (jump == kJumpSlot && !stripped);
}
// The same for all that the kext routes, once check() found nothing.
inline Fault checkRoutes(const Table& t, const Range& image,
                         const uint8_t* const* found, bool stripped) {
  for (size_t i = 0; i < t.routeCount; i++)
    if (!canRoute(image, found[t.routes[i]], stripped))
      return {t.functions[t.routes[i]].symbol,
              "was taken by a plug-in that does not share it", true};
  return {};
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
    size_t jump = routedBy(image, found[i]);  // it covers what was there
    for (size_t h = 0; h < f->holes; h++) {
      const Hole& hole = t.holes[f->firstHole + h];
      if (hole.to != kElsewhere && hole.at >= jump &&
          follow(found[i] + hole.at) != found[hole.to])
        return {t.functions[i].symbol, "calls another function than it did"};
    }
  }
  for (size_t i = 0; i < t.dataCount; i++) {
    const Data& d = t.data[i];
    if (d.hole < routedBy(image, found[d.from]))
      return {d.symbol, "is hidden by another plug-in", true};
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
inline void search(const Table& t, const Range& image, const Range& text,
                   const uint8_t** found) {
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
          found[i] != nullptr ? formAt(t, i, image, found[i]) : nullptr;
      size_t jump = f != nullptr ? routedBy(image, found[i]) : 0;
      for (size_t h = 0; f != nullptr && h < f->holes; h++) {
        const Hole& hole = t.holes[f->firstHole + h];
        if (hole.to == kElsewhere || found[hole.to] != nullptr ||
            hole.at < jump)
          continue;
        const uint8_t* p = follow(found[i] + hole.at);
        if (formAt(t, hole.to, image, p) == nullptr) continue;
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
