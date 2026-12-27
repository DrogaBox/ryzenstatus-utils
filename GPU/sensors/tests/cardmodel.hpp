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
//  One rule is watched at every change of the card (0.10.1): an OD8 state never
//  has more power than was held with it. The model knows what is held only from
//  what the programs asked and were answered (askLimit, tookLimit), never from
//  the kext. A call of the kext that breaks it is a rule broken; when the
//  driver does it by itself, over a sleep, the time it lasts is kept in
//  `above`.
//
#ifndef GPUSENSORS_CARDMODEL_HPP
#define GPUSENSORS_CARDMODEL_HPP

#include <set>

#include "control_logic.hpp"
#include "kern_pmlog.hpp"
#include "simkernel.hpp"

// A card that takes changes. Navi 21 cards differ in their start-up limit and
// in how far it moves; Navi 23 has no kind here because its writing never opens
// (deviceAllowed).
struct CardModel {
  const char* name;
  uint32_t revision;
  uint32_t tableW;       // the start-up limit
  int32_t down, up;      // the OD8 power percent
  uint32_t lowW, highW;  // what the tests ask for, below and above it
};
extern const CardModel kOwnersCard;  // the RX 6800 XT every fact is from
extern const CardModel kOtherCard;   // an RX 6900 XT with made-up numbers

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
  // The card had an OD8 state and a limit above the one held with it.
  struct Above {
    uint64_t fromMs, toMs;
    uint32_t watts, heldW;
    std::string why;
    uint64_t ms() const { return toMs - fromMs; }
  };

  const CardModel* model{&kOwnersCard};
  uint32_t tableW{model->tableW};
  uint32_t limitW{model->tableW};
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
  bool od8KeptInRestart{false};  // a driver whose new start leaves OD8 alone
  bool announced{false};         // the system says that it will sleep,
  uint64_t announcedMs{500};     // this long before the driver's own sleep
  bool uploadDropsLimit{false};  // the firmware goes back to its table's
                                 // limit when the OD table is written
  uint32_t hotC{60}, fanPct{50};
  uint64_t readingAgeMs{0};
  bool readings{true};
  std::function<Fault(const Call&)> fault;
  std::vector<Call> calls;
  std::vector<std::string> broken;
  std::vector<Above> above;
  // The driver's own last limit since the card started over, 0 = none, and the
  // times the card had more than that when it was below the start-up one.
  uint32_t wantsW{0};
  std::vector<Above> hotter;
  uint32_t faults{0};  // calls that were made to fail
  // Limits the driver sends by itself (driverSends): each holds the PowerPlay
  // lock a little longer than it takes, so the kext's next call waits.
  uint32_t driverLimits{0};
  std::vector<uint64_t> higherMs;  // when the driver sent one above the held
  uint64_t lockedUntilMs{0};
  bool inCall{false};
  uint32_t duringW{0};   // sent once, without that lock, during the kext's own
  bool duringFirst{false};  // that one is on the card before the kext's
  uint32_t insistsW{0};  // the driver answers every limit of the kext with this
  bool dropsLimit{false};  // an 0xa1 put the driver's own limit back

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

  // The highest limit a program may have here now: the one it was told it
  // holds, the one it is asking for, or the one it asked for and gave up on
  // when the call was on its way (until the kext's next one).
  uint32_t heldW{0}, runningW{0};
  std::multiset<uint32_t> asked;
  uint32_t mayHaveW() const {
    uint32_t w = heldW != 0 ? heldW : tableW;
    if (!asked.empty() && *asked.rbegin() > w) w = *asked.rbegin();
    return runningW > w ? runningW : w;
  }
  void askLimit(uint32_t w) { asked.insert(w); }
  void tookLimit(gpuctl::Reply r, uint32_t w) {
    if (r == gpuctl::Reply::Ok) heldW = w;
    if (r == gpuctl::Reply::Cancelled || r == gpuctl::Reply::Timeout)
      runningW = w;
    asked.erase(asked.find(w));
    look("the kext's answer");
  }
  void forgetHeld();
  // After every change of the card.
  void look(const char* why);

  void init();
  uint32_t cwdde(void* self, const void* in, uint32_t inSize, void* out,
                 uint32_t* outSize);
  uint32_t od8Set(const void* in, uint32_t inSize, void* out, uint32_t* outSize,
                  Fault f);
  // Another power source: the driver reads the limit and sends the same again.
  void powerSourceChanges();
  // What the framebuffer does at power-up and after a wake.
  void framebufferReads();
  // A whole sleep of `asleepMs`, on the calling thread.
  void sleepAndWake(uint64_t asleepMs);
  uint32_t driversW{0};  // its last one, when the kext sent none after it
  uint64_t driversAtMs{0};
  // The driver's own limit is on the card and hurts nobody: no OD8 state, or
  // not more than it may have.
  bool driversOwn() const {
    return driversW != 0 && limitW == driversW &&
           (od8Stock() || limitW <= mayHaveW());
  }
  // The driver sends a limit of its own, on the calling thread. Never while the
  // Mac sleeps or the driver still wakes up.
  void driverSends(uint32_t watts);
  // The driver starts its power management again, on the same object or a new
  // one; the old one is gone then. `up`: the framebuffer reads the limit after.
  void restartDriver(bool sameObject, bool up = true);
};
extern Card card;

#endif  // GPUSENSORS_CARDMODEL_HPP
