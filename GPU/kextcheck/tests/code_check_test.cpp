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

#include "fake_route.hpp"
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
static Form forms[4];
static const uint8_t routes[]{0, 3};
static const Function functions[]{
    {"_first", 0, 1}, {"_second", 1, 1}, {"_odd", 2, 1}, {"_third", 3, 1}};
static Data data[1];
static Table table{"Made up", functions, 4, forms, holes, data, 1, routes, 2};

static Form formOf(const uint8_t* p, uint16_t n, uint16_t firstHole,
                   uint16_t count) {
  Form f{};
  f.hash = hashOf(p, n, holes + firstHole, count);
  f.prefixLength = n < kPrefix ? n : kPrefix;
  if (count != 0 && holes[firstHole].at < f.prefixLength)
    f.prefixLength = holes[firstHole].at;
  f.prefix = prefixOf(p, f.prefixLength);
  f.length = n;
  f.firstHole = firstHole;
  f.holes = count;
  for (size_t k = 0; k < 3; k++)
    if (kJumps[k] <= n)
      f.after[k] = hashOf(p, kJumps[k], holes + firstHole, count);
  return f;
}
static void makeTable() {
  forms[0] = formOf(kFirst, sizeof(kFirst), 0, 2);
  forms[1] = formOf(kSecond, sizeof(kSecond), 2, 0);
  forms[2] = formOf(kOdd, sizeof(kOdd), 2, 0);
  forms[3] = formOf(kThird, sizeof(kThird), 2, 1);
  data[0] = {"_table", hashOf(kConst, sizeof(kConst), nullptr, 0),
             sizeof(kConst), 14, 0};
}

// The library with its functions at the given places. Behind it in memory, and
// not part of it, stand the hooks of other plug-ins.
struct Library {
  static constexpr size_t kHooks = 64;
  std::vector<uint8_t> bytes;
  size_t at[4], constants;
  explicit Library(size_t gap) : bytes(64 + gap * 5 + 200 + kHooks, 0xcc) {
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
  Range image() const { return {bytes.data(), bytes.size() - kHooks}; }
  uint64_t hook(size_t i) const {
    return reinterpret_cast<uintptr_t>(bytes.data() + image().size + i);
  }
  Fault bySymbol() const {
    const uint8_t* f[4];
    for (int i = 0; i < 4; i++) f[i] = bytes.data() + at[i];
    return check(table, image(), f);
  }
  bool byCode() const {
    const uint8_t* f[4];
    search(table, image(), image(), f);
    for (int i = 0; i < 4; i++)
      if (f[i] != bytes.data() + at[i]) return false;
    return check(table, image(), f).ok();
  }
};

// A plug-in as ours are: it checks the driver with its table and, if that is
// right, routes the functions the table says.
using fakelilu::Jump;
using fakelilu::Result;
struct Plugin {
  const Table& table;
  size_t hook;
  Jump how;
  Fault fault{};
  uint64_t original[4]{};
  bool panic = false;
  void load(Library& l, fakelilu::Patcher& lilu) {
    const uint8_t* f[4];
    for (int i = 0; i < 4; i++) f[i] = l.bytes.data() + l.at[i];
    fault = check(table, l.image(), f);
    if (fault.ok()) fault = checkRoutes(table, l.image(), f, false);
    for (size_t i = 0; fault.ok() && i < table.routeCount; i++) {
      size_t fn = table.routes[i];
      if (lilu.route(l.at[fn], l.hook(hook), how, &original[fn]) ==
          Result::Panic)
        panic = true;
    }
  }
};

// Nothing fixes the order in which Lilu calls its plug-ins.
static void plugins() {
  const uint8_t otherRoutes[]{0, 1};
  const Table other{"Made up", functions, 4,           forms, holes,
                    data,      1,         otherRoutes, 2};
  for (Jump how : {Jump::Slot, Jump::Long})
    for (int order = 0; order < 2; order++) {
      Library l(20);
      fakelilu::Patcher lilu{l.bytes.data(), 8};
      Plugin a{table, 1, how}, b{other, 2, how};
      Plugin &first = order == 0 ? a : b, &second = order == 0 ? b : a;
      first.load(l, lilu);
      second.load(l, lilu);
      bool good = a.fault.ok() && b.fault.ok() && !a.panic && !b.panic;
      Jump kind;
      good = good && first.original[0] == 0 &&
             second.original[0] == l.hook(first.hook) &&
             lilu.chain(l.bytes.data() + l.at[0], &kind) == l.hook(second.hook);
      printf("%s two plug-ins that share a function, %s first, %s: both run\n",
             good ? "ok  " : "FAIL", order == 0 ? "one" : "the other",
             how == Jump::Slot ? "jumps through a slot" : "long jumps");
      if (!good) fails++;
    }
  // One that never asked whether the function is shared, with a short jump.
  for (int order = 0; order < 2; order++) {
    Library l(20);
    fakelilu::Patcher lilu{l.bytes.data(), 8};
    uint64_t original;
    Plugin a{table, 1, Jump::Slot};
    size_t fn = order == 0 ? 0 : 1;  // one it routes, one it only calls
    lilu.route(l.at[fn], l.hook(3), Jump::Short, &original);
    a.load(l, lilu);
    if (order == 0)
      CHECK(!a.fault.ok() && a.fault.shared && !a.panic &&
                strstr(plain(a.fault), "another plug-in") != nullptr,
            "a short jump on a function it routes: it stays off and says who, "
            "instead of the panic Lilu has for that");
    else
      CHECK(a.fault.ok() && !a.panic,
            "a short jump on one it only calls: it runs");
  }
}

// Every function with each of the three jumps, and with a bit changed behind
// the jump.
static void routed() {
  const size_t sizes[]{sizeof(kFirst), sizeof(kSecond), sizeof(kOdd),
                       sizeof(kThird)};
  int good = 0, tried = 0, missed = 0, bits = 0;
  for (size_t f = 0; f < 4; f++)
    for (int k = 0; k < 3; k++) {
      if (kJumps[k] > sizes[f]) continue;
      for (size_t b = kJumps[k] - 1; b < sizes[f]; b++) {
        if ((f == 0 && ((b >= 5 && b < 9) || (b >= 14 && b < 18))) ||
            (f == 3 && b >= 5 && b < 9))
          continue;
        Library l(20);
        fakelilu::Patcher lilu{l.bytes.data(), 8};
        uint64_t original;
        lilu.route(l.at[f], l.hook(1), static_cast<Jump>(k), &original);
        if (b < kJumps[k]) {  // the jump alone
          tried++;
          good += l.bySymbol().ok();
        } else {
          l.bytes[l.at[f] + b] ^= 0x10;
          bits++;
          missed += l.bySymbol().ok();
        }
      }
    }
  CHECK(tried > 0 && good == tried,
        "a function another plug-in routed is still the known one");
  CHECK(bits > 20 && missed == 0, "but not when it differs behind the jump");

  Library inside(20);
  fakelilu::Patcher lilu{inside.bytes.data(), 8};
  uint64_t original;
  lilu.route(inside.at[1],
             reinterpret_cast<uintptr_t>(inside.bytes.data() + inside.at[3]),
             Jump::Short, &original);
  CHECK(!inside.bySymbol().ok(),
        "a jump to another place of the driver is not "
        "a route: refused");
  Library covered(20);
  fakelilu::Patcher second{covered.bytes.data(), 8};
  second.route(covered.at[2], covered.hook(1), Jump::Slot, &original);
  CHECK(!covered.bySymbol().ok(),
        "a jump longer than the function: refused, the next one is damaged");
  Library called(20);
  fakelilu::Patcher third{called.bytes.data(), 8};
  third.route(called.at[2], called.hook(1), Jump::Short, &original);
  CHECK(called.byCode(),
        "without symbols a routed function is found through its caller");
}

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
    f[1] = l.bytes.data() + l.image().size - 4;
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
    search(table, l.image(), l.image(), f);
    CHECK(f[1] == l.bytes.data() + l.at[1],
          "two copies of a function: the one the others call is taken");
    memcpy(&l.bytes[l.at[3] + sizeof(kThird) + 3], kThird, sizeof(kThird));
    search(table, l.image(), l.image(), f);
    CHECK(
        f[3] == nullptr && f[2] == nullptr && !check(table, l.image(), f).ok(),
        "two copies that nothing tells apart: refused");
  }
  {
    std::vector<uint8_t> tiny(7, 0x55);
    const uint8_t* f[4];
    search(table, {tiny.data(), tiny.size()}, {tiny.data(), tiny.size()}, f);
    CHECK(f[0] == nullptr, "a library of a few bytes holds nothing");
    CHECK(textOf({tiny.data(), tiny.size()}).size == 0,
          "and is no Mach-O image");
  }

  routed();
  plugins();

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
    // a long jump must not cut an address in a function a kext routes: Lilu
    // runs a copy of what the jump covers. gen_table.py looks at the whole
    // instructions; here only the bytes are known
    for (size_t i = 0; i < t.routeCount; i++) {
      const Function& r = t.functions[t.routes[i]];
      for (size_t k = 0; k < r.forms; k++) {
        const Form& f = t.forms[r.firstForm + k];
        sound = sound && t.routes[i] < t.count && f.length > 32 &&
                (f.holes == 0 || t.holes[f.firstHole].at > kJumpLong);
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
