//
//  code_check_test - host checks of code_check.hpp, which decides whether a
//  kext may touch the driver it finds. A made-up library of four functions
//  stands in for the driver, moved and damaged in every way that matters; with
//  the address and undefined-behaviour sanitizers.
//
#include "code_check.hpp"

#include <cstdio>
#include <cstring>
#include <vector>

#include "tables.hpp"

using namespace codecheck;

static int fails = 0;
#define CHECK(cond, text)                           \
  do {                                              \
    bool ok_ = (cond);                              \
    if (!ok_) fails++;                              \
    printf("%s %s\n", ok_ ? "ok  " : "FAIL", text); \
  } while (0)

// first  calls second (hole 5) and reads the constants (hole 13)
// second starts like first and calls nothing
// odd    does not start as a function usually does; third calls it
// third  calls odd (hole 5)
static const uint8_t kFirst[]{0x55, 0x48, 0x89, 0xe5, 0xe8, 0,    0,   0,
                              0,    0x89, 0xc3, 0x48, 0x8d, 0x05, 0,   0,
                              0,    0,    0x8b, 0x04, 0x98, 0x5d, 0xc3};
static const uint8_t kSecond[]{0x55, 0x48, 0x89, 0xe5, 0xb8, 7,
                               0,    0,    0,    0x83, 0xc0, 0x01,
                               0x90, 0x90, 0x90, 0x90, 0x5d, 0xc3};
static const uint8_t kOdd[]{0x50, 0x31, 0xc0, 0x59, 0xc3};
static const uint8_t kThird[]{0x55, 0x48, 0x89, 0xe5, 0xe8, 0,    0,    0,   0,
                              0x83, 0xc0, 0x03, 0x90, 0x90, 0x90, 0x5d, 0xc3};
static const uint8_t kConst[]{1, 3, 4, 5, 6, 2, 8, 10};

static const Hole holes[]{{5, 1}, {14, kElsewhere}, {5, 2}};
static uint32_t prefix(const uint8_t* p, size_t n) { return prefixOf(p, n); }
static Form forms[4];
static const Function functions[]{
    {"_first", 0, 1}, {"_second", 1, 1}, {"_odd", 2, 1}, {"_third", 3, 1}};
static Data data[1];
static Table table{"Made up", functions, 4, forms, holes, data, 1};

static void makeTable() {
  forms[0] = {hashOf(kFirst, sizeof(kFirst), holes, 2),
              prefix(kFirst, 5),
              sizeof(kFirst),
              5,
              0,
              2};
  forms[1] = {hashOf(kSecond, sizeof(kSecond), nullptr, 0),
              prefix(kSecond, 16),
              sizeof(kSecond),
              16,
              2,
              0};
  forms[2] = {hashOf(kOdd, sizeof(kOdd), nullptr, 0),
              prefix(kOdd, 5),
              sizeof(kOdd),
              5,
              2,
              0};
  forms[3] = {hashOf(kThird, sizeof(kThird), holes + 2, 1),
              prefix(kThird, 5),
              sizeof(kThird),
              5,
              2,
              1};
  data[0] = {"_table", hashOf(kConst, sizeof(kConst), nullptr, 0),
             sizeof(kConst), 14, 0};
}

// The library with its functions at the given places.
struct Library {
  std::vector<uint8_t> bytes;
  size_t at[4], constants;
  explicit Library(size_t gap) : bytes(64 + gap * 5 + 200, 0xcc) {
    size_t p = 64;
    auto put = [&](const uint8_t* b, size_t n) {
      memcpy(&bytes[p], b, n);
      size_t start = p;
      p += n + gap;
      return start;
    };
    at[1] = put(kSecond, sizeof(kSecond));
    at[0] = put(kFirst, sizeof(kFirst));
    at[3] = put(kThird, sizeof(kThird));
    at[2] = put(kOdd, sizeof(kOdd));
    constants = put(kConst, sizeof(kConst));
    lead(at[0] + 5, at[1]);
    lead(at[0] + 14, constants);
    lead(at[3] + 5, at[2]);
  }
  void lead(size_t hole, size_t to) {
    int32_t rel = static_cast<int32_t>(to) - static_cast<int32_t>(hole) - 4;
    memcpy(&bytes[hole], &rel, 4);
  }
  Range image() const { return {bytes.data(), bytes.size()}; }
  Fault bySymbol() const {
    const uint8_t* f[4];
    for (int i = 0; i < 4; i++) f[i] = bytes.data() + at[i];
    return check(table, image(), f);
  }
  bool byCode() const {
    const uint8_t* f[4];
    search(table, image(), f);
    for (int i = 0; i < 4; i++)
      if (f[i] != bytes.data() + at[i]) return false;
    return check(table, image(), f).ok();
  }
};

int main() {
  makeTable();
  CHECK(Library(1).bySymbol().ok() && Library(37).bySymbol().ok(),
        "the same code in two places passes, though its addresses changed");
  CHECK(Library(1).byCode() && Library(37).byCode(),
        "and is found by the code alone, the odd one through its caller");

  // every single bit of every function, the four-byte addresses left out
  {
    int missed = 0, tried = 0;
    const size_t sizes[]{sizeof(kFirst), sizeof(kSecond), sizeof(kOdd),
                         sizeof(kThird)};
    for (int f = 0; f < 4; f++)
      for (size_t b = 0; b < sizes[f]; b++) {
        bool hole = (f == 0 && ((b >= 5 && b < 9) || (b >= 14 && b < 18))) ||
                    (f == 3 && b >= 5 && b < 9);
        if (hole) continue;
        for (int bit = 0; bit < 8; bit++) {
          Library l(9);
          l.bytes[l.at[f] + b] ^= 1 << bit;
          tried++;
          if (l.bySymbol().ok() || l.byCode()) missed++;
        }
      }
    CHECK(tried == (15 + 18 + 5 + 13) * 8 && missed == 0,
          "one bit of any function changed: refused");
  }
  {
    Library l(9);
    l.lead(l.at[0] + 5, l.at[3]);
    Fault f = l.bySymbol();
    CHECK(!f.ok() && strcmp(f.symbol, "_first") == 0,
          "a call that leads to another function: refused, by name");
    CHECK(!l.byCode(), "also without symbols");
  }
  {
    Library l(9);
    l.bytes[l.constants + 5] ^= 1;
    Fault f = l.bySymbol();
    CHECK(!f.ok() && strcmp(f.symbol, "_table") == 0,
          "a constant with another value: refused, by name");
    Library far(9);
    int32_t rel = 0x7fffff00;
    memcpy(&far.bytes[far.at[0] + 14], &rel, 4);
    CHECK(!far.bySymbol().ok(),
          "constants that would be outside the library: refused, not read");
  }
  {
    Library l(9);
    const uint8_t* f[4];
    for (int i = 0; i < 4; i++) f[i] = l.bytes.data() + l.at[i];
    const uint8_t* keep = f[1];
    f[1] = nullptr;
    CHECK(strcmp(check(table, l.image(), f).why, "not found") == 0,
          "a function without an address: refused");
    f[1] = l.bytes.data() + l.bytes.size() - 4;
    CHECK(!check(table, l.image(), f).ok(),
          "an address too near the end: refused, not read past it");
    f[1] = l.bytes.data() - 1;
    CHECK(!check(table, l.image(), f).ok(), "one before the start: refused");
    f[1] = keep;
    CHECK(check(table, l.image(), f).ok(), "and with the right one it passes");
  }
  {
    Library l(40);
    memcpy(&l.bytes[l.at[1] + sizeof(kSecond) + 3], kSecond, sizeof(kSecond));
    const uint8_t* f[4];
    search(table, l.image(), f);
    CHECK(f[1] == l.bytes.data() + l.at[1],
          "two copies of a function: the one the others call is taken");
    memcpy(&l.bytes[l.at[3] + sizeof(kThird) + 3], kThird, sizeof(kThird));
    search(table, l.image(), f);
    CHECK(
        f[3] == nullptr && f[2] == nullptr && !check(table, l.image(), f).ok(),
        "two copies that nothing tells apart: refused");
  }
  {
    std::vector<uint8_t> tiny(7, 0x55);
    const uint8_t* f[4];
    search(table, {tiny.data(), tiny.size()}, f);
    CHECK(f[0] == nullptr, "a library of a few bytes holds nothing");
    CHECK(textOf({tiny.data(), tiny.size()}).size == 0,
          "and is no Mach-O image");
  }

  // ---- the kexts' own tables hang together ----
  bool sound = true;
  for (const Checked& c : kChecked) {
    const Table& t = *c.table;
    sound = sound && t.count <= kMaxFunctions && t.count < kElsewhere;
    for (size_t i = 0; i < t.count; i++)
      for (size_t k = 0; k < t.functions[i].forms; k++) {
        const Form& f = t.forms[t.functions[i].firstForm + k];
        size_t last = 0;
        sound = sound && f.length >= f.prefixLength && f.prefixLength > 0 &&
                f.prefixLength <= kPrefix;
        for (size_t h = 0; h < f.holes; h++) {
          const Hole& hole = t.holes[f.firstHole + h];
          sound = sound && hole.at >= last && hole.at + 4 <= f.length &&
                  (hole.to == kElsewhere || hole.to < t.count);
          last = hole.at + 4;
        }
      }
    for (size_t i = 0; i < t.dataCount; i++)
      sound = sound && t.data[i].from < t.count &&
              t.functions[t.data[i].from].forms == 1;
  }
  CHECK(sound, "every offset of the kexts' tables is inside its function");
  printf("%s\n", fails == 0 ? "ALL PASSED" : "FAILED");
  return fails == 0 ? 0 : 1;
}
