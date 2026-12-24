//
//  cardmodel.hpp - a model of the RX 6800 XT and its driver, for holdtest.cpp.
//
//  What it does, and where that was seen (the owner's card, 25G342/25G429):
//  - the escapes 0x2a, 0x6e, 0x9f, 0xa0 and 0xa1 with their exact sizes;
//  - the start-up power limit comes back by itself over a sleep (the driver
//    writes its table again, then sends the limit once more), while an OD8
//    state stays on the card although the driver keeps nothing for its replay;
//  - the stock GFX maximum moves a few MHz across a wake;
//  - nothing may be called from the start of ppSleep until 2 s after the
//    framebuffer read the limit again, nor on an object that is gone.
//  Every rule broken is kept in `broken`; any call can be made to fail.
//
#ifndef GPUSENSORS_CARDMODEL_HPP
#define GPUSENSORS_CARDMODEL_HPP

#include "control_logic.hpp"
#include "kern_pmlog.hpp"
#include "simkernel.hpp"

struct Card {
  enum class Fault {
    None,
    Busy,       // the PowerPlay lock was busy: refused, nothing done
    NoData,     // answered 0 and did nothing: blocked, or on its way down
    Refused,    // the power firmware said no
    Ignored,    // answered 0, but the value is not there afterwards
    Wrong,      // another value ends up on the card
    Hang,       // it takes 6 s, longer than a program waits
    SendsLimit  // 0xa1 only: the driver sends its own limit during the call
  };
  struct Call {
    uint64_t atMs;
    uint32_t escape;
    uint32_t watts;  // 0x6e
    bool stock;      // 0xa1: the stock state
    uint32_t limitBefore;
    bool od8StockBefore;
    Fault fault;
  };

  uint32_t tableW{240};
  uint32_t limitW{240};
  gpuctl::Od8InitialOut table{};
  int32_t cur[gpuctl::kOd8Count]{};
  uint32_t notAllowed{0xfffcc0f2};
  int objects[8]{};
  int* object{nullptr};
  int hwmgrs[8]{};  // each inside its object
  int* hwmgr{nullptr};
  bool asleep{false};
  bool stopping{false};          // powering off, or the GPU went away
  uint64_t readyAtMs{0};         // calls are fine from here on
  bool od8LostInSleep{false};    // a card that forgets OD8 over a sleep
  bool uploadDropsLimit{false};  // the firmware goes back to its table's
                                 // limit when the OD table is written
  uint32_t hotC{60}, fanPct{50};
  uint64_t readingAgeMs{0};
  bool readings{true};
  std::function<Fault(const Call&)> fault;
  std::vector<Call> calls;
  std::vector<std::string> broken;

  static uint64_t ms() { return sim::now() / 1000000; }
  void breaks(const std::string& what) {
    sim::log("RULE BROKEN: %s", what.c_str());
    broken.push_back(what);
  }
  bool od8Stock() const {
    for (uint32_t i = 0; i < gpuctl::kOd8Count; i++) {
      if (i >= 10 && i <= 13) continue;  // hidden: current 0
      int32_t d = table.e[i].def;
      if (i <= 1 ? (cur[i] > d || cur[i] < d - gpuctl::kOd8DriftMHz)
                 : cur[i] != d)
        return false;
    }
    return true;
  }
  bool stock() const { return od8Stock() && limitW == tableW; }
  void toStock() {
    limitW = tableW;
    for (uint32_t i = 0; i < gpuctl::kOd8Count; i++) cur[i] = table.e[i].def;
    for (uint32_t i = 10; i <= 13; i++) cur[i] = 0;
  }

  void init();
  uint32_t cwdde(void* self, const void* in, uint32_t inSize, void* out,
                 uint32_t* outSize);
  uint32_t od8Set(const void* in, uint32_t inSize, void* out, uint32_t* outSize,
                  Fault f);
  // What the framebuffer does at power-up and after a wake.
  void framebufferReads();
  // A whole sleep of `asleepMs`, on the calling thread.
  void sleepAndWake(uint64_t asleepMs);
  // The driver starts its power management again, on the same object or a new
  // one; the old one is gone then. `up`: the framebuffer reads the limit after.
  void restartDriver(bool sameObject, bool up = true);
};
extern Card card;

#endif  // GPUSENSORS_CARDMODEL_HPP
