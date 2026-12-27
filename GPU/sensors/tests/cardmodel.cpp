//
//  cardmodel.cpp - see cardmodel.hpp.
//
#include "cardmodel.hpp"
#include "kern_control.hpp"

using namespace gpuctl;

Card card;
const CardModel kOwnersCard{"RX 6800 XT", 0xC1, 240, -6, 9, 230, 260};
const CardModel kOtherCard{"RX 6900 XT", 0xC0, 272, -12, 12, 250, 290};

namespace {
constexpr uint32_t kBusy = 0xE00002BC;

// The driver's own functions; the kext's wrappers are reached through
// sim::entryPoint, as the driver's callers do.
uint64_t ppInitialize(void* self, void*) {
  card.readyAtMs = ~0ULL;
  card.object = static_cast<int*>(self);
  card.wantsW = 0;
  card.hwmgr = &card.hwmgrs[card.object - card.objects];
  sim::sleepMs(20);
  if (card.od8KeptInRestart)
    card.limitW = card.tableW;
  else
    card.toStock();
  card.look("a new start of the driver");
  return 0;
}
uint64_t workLoadPolicy(void*, uint32_t) { return 1; }
uint64_t getPowerLimit(void*, uint32_t* watts) {
  *watts = card.limitW;
  return kPPResultOK;
}
void sendLimit(uint32_t watts);
uint64_t setPowerLimit(void*, const SetLimit* r) {
  if (!card.duringFirst) card.limitW = r->watts;
  card.look("a limit sent");
  if (card.duringW != 0 && card.inCall) {
    sim::spawn("driver", [w = card.duringW] {
      card.driversW = card.wantsW = w;
      card.driverLimits++;
      sendLimit(w);
    });
    card.duringW = 0;
    bool first = card.duringFirst;
    card.duringFirst = false;
    sim::sleepMs(1);
    if (first) card.limitW = r->watts;
    card.look("the kext's limit came last");
  }
  return 0;
}
uint64_t refusePowerLimit(void*, const SetLimit*) { return 2; }
bool gRefuseNextLimit = false;
uint64_t setPowerLimitEntry(void* smu, const SetLimit* r) {
  return gRefuseNextLimit ? refusePowerLimit(smu, r) : setPowerLimit(smu, r);
}
uint64_t ppSleep(void*) {
  card.asleep = true;
  card.wantsW = 0;
  card.look("a sleep");
  sim::sleepMs(5);
  return 0;
}
uint64_t ppWake(void*) {
  sim::sleepMs(5);
  return 0;
}
uint32_t ppCwdde(void* self, const void* in, uint32_t inSize, void* out,
                 uint32_t* outSize) {
  return card.cwdde(self, in, inSize, out, outSize);
}

void sendLimit(uint32_t watts) {
  SetLimit r{0, 0, static_cast<uint16_t>(watts)};
  reinterpret_cast<uint64_t (*)(void*, const SetLimit*)>(
      sim::entryPoint(kSetLimitSymbol))(card.hwmgr, &r);
}
template <size_t N>
std::vector<uint8_t> bytes(const uint8_t (&b)[N]) {
  return std::vector<uint8_t>(b, b + N);
}
}  // namespace

// Nobody holds anything on a card at stock. If the driver sent the limit there
// itself, one may still be held: the kext knows.
void Card::forgetHeld() {
  if (!od8Stock() || (limitW != tableW && limitW != driversW)) return;
  GPUControl::WriteState w;
  if (limitW == driversW && GPUControl::writeState(&w) && w.heldW != tableW)
    return;
  heldW = 0;
}
void Card::look(const char* why) {
  forgetHeld();
  bool on = !asleep && !stopping && !od8Stock() && limitW > mayHaveW();
  bool was = !above.empty() && above.back().toMs == ~0ULL;
  if (was && !on) {
    above.back().toMs = ms();
    sim::log("the card: no longer above the held limit, after %llu ms",
             above.back().ms());
  }
  if (on && !was) {
    above.push_back({ms(), ~0ULL, limitW, mayHaveW(), why});
    sim::log("the card: %u W with an OD8 state held at %u W: %s", limitW,
             mayHaveW(), why);
  }
  on = !asleep && !stopping && wantsW < tableW && wantsW != 0 && limitW > wantsW;
  was = !hotter.empty() && hotter.back().toMs == ~0ULL;
  if (was && !on) hotter.back().toMs = ms();
  if (on && !was) {
    hotter.push_back({ms(), ~0ULL, limitW, wantsW, why});
    sim::log("the card: %u W and the driver wants %u W: %s", limitW, wantsW,
             why);
  }
}

// The OD8 data the owner's card gave on 2026-11-19.
void Card::init() {
  tableW = model->tableW;
  object = &objects[0];
  hwmgr = &hwmgrs[0];
  table = Od8InitialOut{};
  table.count = kOd8Count;
  table.caps = 0x33f0d;
  auto& e = table.e;
  e[0] = Od8Entry{0x1, 500, 2800, 2354, 0, 0};
  e[1] = Od8Entry{0x1, 500, 2800, 500, 0, 0};
  e[8] = Od8Entry{0x4, 2000, 2150, 2000, 0, 0};
  e[9] = Od8Entry{0x8, model->down, model->up, 0, 0, 0};
  e[10] = Od8Entry{0, 1200, 3500, 700, 0, 0};
  e[11] = Od8Entry{0, 1200, 3500, 3500, 0, 0};
  e[12] = Od8Entry{0, 25, 100, 70, 0, 0};
  e[14] = Od8Entry{0x100, 0, 1, 0, 0, 0};
  e[15] = Od8Entry{0x200, 0, 1, 1, 0, 0};
  e[16] = Od8Entry{0x400, 0, 1, 0, 0, 0};
  e[17] = Od8Entry{0x800, 0, 1, 0, 0, 0};
  e[18] = Od8Entry{0x1000, 0, 1, 0, 0, 0};
  const int32_t t[5] = {30, 50, 56, 63, 70}, s[5] = {20, 36, 52, 68, 100};
  for (uint32_t k = 0; k < kOd8CurvePoints; k++) {
    e[od8CurveTempId(k)] = Od8Entry{0x2000, 25, 100, t[k], 0, 0};
    e[od8CurveSpeedId(k)] = Od8Entry{0x2000, 20, 100, s[k], 0, 0};
  }
  e[35] = Od8Entry{0x200, 30, 30, 30, 0, 0};
  e[36] = Od8Entry{0x10000, 0, 3, 3, 0, 0};
  e[37] = Od8Entry{0x20000, 881, 1075, 1075, 0, 0};
  toStock();

  sim::gpu = new IOService;
  sim::gpu->setProperty("vendor-id", kVendorAMD, 32);
  sim::gpu->setProperty("device-id", 0x73BF, 32);
  sim::gpu->setProperty("revision-id", model->revision, 32);
  auto* replay = new OSData;
  replay->bytes = {0x0c, 0, 0, 0, 0, 0, 0, 0, 0x02, 0, 0, 0};
  sim::gpu->table.setObject("PP_CNEscapeInput", replay);
  replay->release();

  auto fn = [](auto* f) { return reinterpret_cast<void*>(f); };
  sim::driver[kPPInitSymbol] = {bytes(kPPInitEntry), fn(ppInitialize), false};
  sim::driver[kPolicySymbol] = {bytes(kPolicyEntry), fn(workLoadPolicy), false};
  sim::driver[kGetLimitSymbol] = {bytes(kGetLimitEntry), fn(getPowerLimit),
                                  false};
  sim::driver[kSetLimitSymbol] = {bytes(kSetLimitEntry), fn(setPowerLimitEntry),
                                  false};
  sim::driver[kSleepSymbol] = {bytes(kSleepWakeEntry), fn(ppSleep), false};
  sim::driver[kWakeSymbol] = {bytes(kSleepWakeEntry), fn(ppWake), false};
  sim::driver[kCwddeSymbol] = {bytes(kCwddeEntry), fn(ppCwdde), true};
}

uint32_t Card::cwdde(void* self, const void* in, uint32_t inSize, void* out,
                     uint32_t* outSize) {
  sim::step("call");
  EscapeHeader h;
  memcpy(&h, in, sizeof(h));
  uint32_t escape = h.code & 0xffff;
  forgetHeld();
  if (self != object) breaks("a call on an object that is gone");
  if (stopping) breaks("a call while the GPU goes away");
  if (asleep) breaks("a call between sleep and wake");
  if (ms() < readyAtMs) breaks("a call before the driver finished its wake");
  Call c{ms(), escape, 0, false, limitW, od8Stock(), Fault::None};
  if (escape == kEscapeSetPackagePowerLimit) {
    c.watts = static_cast<const SetLimitIn*>(in)->watts;
    if (!od8Stock() && c.watts > mayHaveW())
      breaks("a limit above the held one, with an OD8 state on the card");
    // Even if the kext only thinks that the lower one was not taken.
    if (!od8Stock() && c.watts == tableW && limitW < tableW &&
        mayHaveW() == tableW && asked.count(tableW) == 0)
      breaks("a lower limit taken off with an OD8 state on the card");
    if (asked.count(c.watts) != 0)
      runningW = c.watts;
    else if (runningW != c.watts)
      runningW = 0;
  }
  if (escape == kEscapeOd8Set) {
    Od8SetIn want;
    memcpy(&want, in, sizeof(want));
    c.stock =
        want.e[od8CurveTempId(0)].reset == 1 &&
        want.e[kOd8ZeroRpm].value == 1 &&
        want.e[kOd8GfxMax].value <= table.e[kOd8GfxMax].def &&
        want.e[kOd8GfxMax].value >= table.e[kOd8GfxMax].def - kOd8DriftMHz &&
        want.e[kOd8GfxMin].value == table.e[kOd8GfxMin].def &&
        want.e[kOd8GfxVolt].value == table.e[kOd8GfxVolt].def;
  }
  Fault f = fault ? fault(c) : Fault::None;
  c.fault = f;
  while (ms() < lockedUntilMs) sim::sleepMs(1);
  inCall = true;
  if (f != Fault::None && f != Fault::SendsLimit) faults++;
  calls.push_back(c);
  sim::sleepMs(f == Fault::Hang ? 6000 : 1);
  if (f == Fault::Hang) f = Fault::None;
  if (f == Fault::Busy) {
    inCall = false;
    return kBusy;
  }

  uint32_t ret = kRetUnsupported;
  switch (escape) {
    case kEscapeIsGPUAccessible: {
      if (inSize != 16 || *outSize != sizeof(AccessOut)) breaks("0x2a sizes");
      AccessOut a{sizeof(AccessOut), f == Fault::None ? 1u : 0u, 0};
      memcpy(out, &a, sizeof(a));
      ret = kRetOK;
      break;
    }
    case kEscapeSetPackagePowerLimit: {
      if (inSize != sizeof(SetLimitIn) || out != nullptr || *outSize != 0)
        breaks("0x6e sizes");
      // Only the driver's own limit may be outside of the card's range.
      if (c.watts != wantsW &&
          (c.watts < tableW * static_cast<uint32_t>(100 + model->down) / 100 ||
           c.watts > tableW * static_cast<uint32_t>(100 + model->up) / 100))
        breaks("a limit out of the range");
      ret = kRetOK;
      if (f == Fault::Ignored || f == Fault::NoData) break;
      gRefuseNextLimit = f == Fault::Refused;
      sendLimit(f == Fault::Wrong ? c.watts - 5 : c.watts);
      gRefuseNextLimit = false;
      if (f == Fault::Refused)
        ret = kBusy;
      else if (limitW == c.watts && c.watts != wantsW)
        driversW = 0;
      if (insistsW != 0)
        sim::spawn("driver", [] {
          sim::sleepMs(10);
          if (card.insistsW != 0) card.driverSends(card.insistsW);
        });
      break;
    }
    case kEscapeOd8Initial:
      if (inSize != 16 || *outSize != sizeof(Od8InitialOut))
        breaks("0x9f sizes");
      if (f == Fault::None) memcpy(out, &table, sizeof(table));
      ret = f == Fault::Refused ? kBusy : kRetOK;
      break;
    case kEscapeOd8Current: {
      if (inSize != 16 || *outSize != sizeof(Od8CurrentOut))
        breaks("0xa0 sizes");
      Od8CurrentOut o;
      memcpy(&o, out, sizeof(o));
      if (f == Fault::None) {
        memcpy(o.cur, cur, sizeof(cur));
        o.notAllowed = notAllowed;
        memcpy(out, &o, sizeof(o));
      }
      ret = f == Fault::Refused ? kBusy : kRetOK;
      break;
    }
    case kEscapeOd8Set:
      ret = od8Set(in, inSize, out, outSize, f);
      break;
    default:
      breaks("an escape the kext never sends");
  }
  inCall = false;
  sim::step("call over");
  return ret;
}

uint32_t Card::od8Set(const void* in, uint32_t inSize, void* out,
                      uint32_t* outSize, Fault f) {
  Od8SetIn want;
  if (inSize != sizeof(want) || *outSize != sizeof(Od8CurrentOut)) {
    breaks("0xa1 sizes");
    return kRetUnsupported;
  }
  memcpy(&want, in, sizeof(want));
  if (!od8ShapeOk(want)) breaks("a malformed 0xa1");
  if (f == Fault::NoData) return kRetOK;
  if (f == Fault::Refused) return kBusy;
  for (uint32_t i = 0; i < kOd8Count; i++) {
    if (want.e[i].requested != 1 || f == Fault::Ignored) continue;
    cur[i] = want.e[i].reset == 1 ? table.e[i].def : want.e[i].value;
  }
  if (f == Fault::Wrong) cur[kOd8GfxMax] -= 300;
  // The driver's own limit can come between the kext's last look and this call.
  bool justNow = driversW != 0 && ms() - driversAtMs <= 7;
  if (!od8Stock() && limitW > mayHaveW() && !justNow)
    breaks("an OD8 state over a limit above the held one");
  dropsLimit |= uploadDropsLimit || f == Fault::SendsLimit;
  if (uploadDropsLimit) limitW = tableW;
  look("the OD8 call dropped the limit");
  if (f == Fault::SendsLimit) {
    wantsW = tableW;
    sendLimit(tableW);
  }
  Od8CurrentOut o;
  memcpy(&o, out, sizeof(o));
  memcpy(o.cur, cur, sizeof(cur));
  o.notAllowed = notAllowed;
  memcpy(out, &o, sizeof(o));
  return kRetOK;
}

void Card::driverSends(uint32_t watts) {
  while (inCall) sim::sleepMs(1);
  if (asleep || stopping || ms() < readyAtMs) return;
  driverLimits++;
  if (!od8Stock() && watts > mayHaveW()) higherMs.push_back(ms());
  driversW = wantsW = watts;
  driversAtMs = ms();
  lockedUntilMs = ms() + 5;
  sim::log("-- the driver sends %u W --", watts);
  sendLimit(watts);
}
void Card::powerSourceChanges() {
  while (inCall) sim::sleepMs(1);
  sim::log("-- another power source, %u W again --", limitW);
  sendLimit(limitW);
}
void Card::framebufferReads() {
  uint32_t w = 0;
  reinterpret_cast<uint64_t (*)(void*, uint32_t*)>(
      sim::entryPoint(kGetLimitSymbol))(hwmgr, &w);
  readyAtMs = ms() + kWakeReadyMarginMs;
}
void Card::sleepAndWake(uint64_t asleepMs) {
  auto event = [this](const char* symbol) {
    reinterpret_cast<uint64_t (*)(void*)>(sim::entryPoint(symbol))(object);
  };
  if (stopping || asleep) return;
  if (announced) {
    sim::log("-- the system will sleep --");
    sim::systemMessage(kIOMessageSystemWillSleep);
    if (announcedMs != 0) sim::sleepMs(announcedMs);
    if (stopping || asleep) return;
  }
  sim::log("-- sleep --");
  event(kSleepSymbol);
  sim::sleepMs(asleepMs);
  // The driver powers the card up: its table goes to the firmware again.
  limitW = tableW;
  table.e[kOd8GfxMax].def = table.e[kOd8GfxMax].def == 2354 ? 2359 : 2354;
  if (od8LostInSleep) toStock();
  readings = true;
  sim::sleepMs(50);
  readyAtMs = ~0ULL;
  asleep = false;
  look("the driver's own limit after a sleep");
  event(kWakeSymbol);
  sim::log("-- awake --");
  sim::sleepMs(300);
  framebufferReads();
  sendLimit(tableW);
}
void Card::restartDriver(bool sameObject, bool up) {
  if (stopping || asleep) return;
  sim::log("-- the driver starts again, %s object --",
           sameObject ? "the same" : "a new");
  reinterpret_cast<uint64_t (*)(void*, void*)>(sim::entryPoint(kPPInitSymbol))(
      sameObject ? object : object + 1, nullptr);
  sim::sleepMs(200);
  if (up) framebufferReads();
}

// ------------------------------------------------- the copy of the PMLog --
bool PMLogCopy::snapshot(uint8_t* out, uint64_t* ageNs, uint64_t* samples) {
  if (samples) *samples = 1;
  if (!card.readings) return false;
  memset(out, 0, gpusens::kLogBytes);
  auto put = [out](size_t id, uint32_t v) {
    const uint32_t one = 1;
    memcpy(out + 4 + 8 * id, &one, 4);
    memcpy(out + 8 + 8 * id, &v, 4);
  };
  put(27, card.hotC);
  put(15, card.fanPct);
  *ageNs = card.readingAgeMs * 1000000;
  return true;
}
void PMLogCopy::invalidate() {}
