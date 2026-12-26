// holdtest - runs kext/kern_control.cpp itself, unchanged, against a model of
// the card and its driver (cardmodel.hpp) on a small simulated kernel
// (simkernel.hpp). It asks what controltest cannot: that a power limit and a
// fan, clock or voltage change are held together, and that whatever goes
// wrong, and whenever, both go back.
//
//   holdtest            every check; exit status 0 = all passed
//   holdtest -v <text>  only the checks whose name has <text>, with the log
//
// The kext's code is a library of its own, so each check starts from the state
// it is loaded with.
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "cardmodel.hpp"
#include "control_logic.hpp"
#include "kern_control.hpp"
#include "simkernel.hpp"

using namespace gpuctl;
using Fault = Card::Fault;

namespace {

// ------------------------------------------------------- inside one check ----
bool gFailed = false;
std::string gOutput;  // what failed, with the last log lines
void check(bool ok, const std::string& what) {
  if (ok) return;
  if (!gFailed) gOutput += "    " + what + "\n" + sim::tail();
  gFailed = true;
}
constexpr uint64_t kGap = kMinChangeGapMs + 100;

// The owner's everyday undervolt (2026-12-22), and another one.
Od8Want undervolt() {
  Od8Want w{};
  const int32_t t[5] = {30, 40, 44, 46, 48}, s[5] = {20, 36, 52, 68, 100};
  w.curve = true;
  for (uint32_t k = 0; k < kOd8CurvePoints; k++) {
    w.temp[k] = t[k];
    w.speed[k] = s[k];
  }
  w.zeroRpmOff = true;
  w.gfxMaxMHz = 2404;
  w.overclock = true;
  w.voltMV = 1000;
  return w;
}
Od8Want onlyVolt() {
  Od8Want w{};
  w.voltMV = 1025;
  return w;
}

struct Status {
  uint64_t v[kStatusCount];
  bool flag(uint64_t f) const { return (v[kStFlags] & f) != 0; }
  uint32_t heldW() const { return static_cast<uint32_t>(v[kStHeldW]); }
  uint64_t od8() const { return v[kStOd8Held]; }
  WriteOff off() const { return static_cast<WriteOff>(v[kStWriteOff]); }
  bool quiet() const { return !flag(kFlagReverting) && !flag(kFlagSleeping); }
};
struct Client {
  uint64_t id{GPUControl::openClient()};
  uint32_t closed{0};
  Reply set(uint32_t w) {
    bool mine = asks(w);
    return took(w, mine, say("set", w, GPUControl::set(id, w, 0, &closed)));
  }
  Reply raise(uint32_t w) {
    bool mine = asks(w);
    return took(
        w, mine,
        say("raise", w, GPUControl::set(id, w, kSetWantRaise, &closed)));
  }
  // The card's own watch learns what may be held from the programs alone. A
  // limit counts from the moment its owner asks for it; the start-up one from
  // anybody else only means that it wants nothing.
  bool asks(uint32_t w) {
    bool mine = w != card.tableW || status().flag(kFlagMine);
    if (mine) card.askLimit(w);
    return mine;
  }
  Reply took(uint32_t w, bool mine, Reply r) {
    if (mine) card.tookLimit(r, w);
    return r;
  }
  Reply od8(const Od8Want& w) {
    uint64_t in[kOd8WireCount] = {kChannelVersion};
    in[1] = (w.curve ? kOd8WantCurve : 0) |
            (w.zeroRpmOff ? kOd8WantZeroRpmOff : 0) |
            (w.overclock ? kOd8WantOverclock : 0);
    for (uint32_t k = 0; k < kOd8CurvePoints; k++) {
      in[2 + k] = static_cast<uint64_t>(w.curve ? w.temp[k] : 0);
      in[7 + k] = static_cast<uint64_t>(w.curve ? w.speed[k] : 0);
    }
    in[12] = static_cast<uint64_t>(w.gfxMaxMHz);
    in[13] = static_cast<uint64_t>(w.gfxMinMHz);
    in[14] = static_cast<uint64_t>(w.voltMV);
    uint32_t why = 0;
    return say("od8", static_cast<uint32_t>(w.voltMV),
               GPUControl::setOd8(id, in, kOd8WireCount, &closed, &why));
  }
  Reply release() { return say("release", 0, GPUControl::release(id)); }
  Reply alive() { return GPUControl::alive(id); }
  void close() {
    sim::log("client %llu closes", id);
    GPUControl::closed(id, &closed);
  }
  Status status() const {
    Status s;
    GPUControl::status(id, s.v);
    return s;
  }
  Reply say(const char* what, uint32_t v, Reply r) const {
    sim::log("client %llu: %s %u -> %s", id, what, v,
             replyText(static_cast<uint64_t>(r)));
    return r;
  }
};
// Time passes; `c` says it is still there every 5 s, like the app.
void wait(uint64_t ms, Client* c = nullptr) {
  while (ms != 0) {
    uint64_t part = ms < 5000 ? ms : 5000;
    sim::sleepMs(part);
    ms -= part;
    if (c != nullptr) c->alive();
  }
}

// What the kext says is what the card has. `quiet` = nothing is on its way.
void agrees(const std::string& when) {
  Client looker;
  Status s = looker.status();
  if (!s.quiet()) return;
  char now[160];
  snprintf(now, sizeof(now),
           " (kext: %u W, OD8 held %llu, flags %llu; card: %u W, OD8 %s)",
           s.heldW(), s.od8(), s.v[kStFlags], card.limitW,
           card.od8Stock() ? "stock" : "changed");
  if (card.driversOwn()) return;
  if (!s.flag(kFlagChanged))
    check(card.stock(), when + ": the kext says stock, the card is not" + now);
  if (s.flag(kFlagOff)) return;
  check(s.heldW() == card.limitW, when + ": the limit is another one" + now);
  check((s.od8() == 0) == card.od8Stock(),
        when + ": OD8 is not as the kext says" + now);
  check((s.heldW() != card.tableW || s.od8() != 0) == s.flag(kFlagOwned),
        when + ": something is held and nobody holds it" + now);
}
uint32_t notBack() {
  GPUControl::WriteState w;
  return GPUControl::writeState(&w) ? w.left : ~0U;
}
void backAtStock(const std::string& when) {
  Client looker;
  Status s = looker.status();
  check(card.stock() || card.driversOwn(),
        when + ": the card is not back at stock");
  check(!s.flag(kFlagChanged) && s.heldW() == card.tableW && s.od8() == 0 &&
            notBack() == 0,
        when + ": the kext does not say stock");
}
// The time the driver itself may leave an OD8 state above its limit: when the
// OD8 call drops the limit, until the kext's next two calls; when it starts its
// power management again without a word, until it may be called again.
constexpr uint64_t kUploadMs = 10;
constexpr uint64_t kDriverStartMs = 400 + kWakeReadyMarginMs;
// The same after a wake, for what could not go back before the sleep.
constexpr uint64_t kWakeMs = 500 + kWakeReadyMarginMs;
// And when the driver sends a limit of its own: until its call is over and the
// kext's two are, and before that a change that was running already.
constexpr uint64_t kAnswerMs = 10;
constexpr uint64_t kAnswerLaterMs = kAnswerMs + kUploadMs;
uint64_t longestAbove() {
  uint64_t most = 0;
  for (auto& a : card.above) most = std::max(most, a.ms());
  return most;
}
// The driver had insisted by the end of `a`: the kext answers at its own pace.
bool insisted(const Card::Above& a) {
  uint32_t times = 0;
  uint64_t last = 0;
  for (uint64_t t : card.higherMs) {
    if (t > a.toMs) break;
    if (t - last >= kOutdoneCalmMs) times = 0;
    times++;
    last = t;
  }
  return times > kOutdoneTimes;
}
void noRuleBroken() {
  for (auto& b : card.broken) check(false, b);
  for (auto& a : card.above) {
    std::string what = std::to_string(a.watts) + " W, held with " +
                       std::to_string(a.heldW) + " W: " + a.why;
    check(a.toMs != ~0ULL, "at the end: " + what);
    // With a call that fails the driver's own limit can be there for a while.
    if (card.faults != 0) continue;
    // Nothing failed: never more power than was held, not even for a moment.
    uint64_t may = card.od8KeptInRestart    ? kDriverStartMs
                   : card.driverLimits != 0 ? kAnswerLaterMs
                   : card.dropsLimit        ? kUploadMs
                                            : 0;
    if (insisted(a)) may = kOutdonePaceMs + kAnswerLaterMs;
    check(a.ms() <= may, "for " + std::to_string(a.ms()) + " ms " + what);
  }
  for (auto& a : card.hotter) {
    std::string what = std::to_string(a.watts) + " W, the driver wants " +
                       std::to_string(a.heldW) + " W: " + a.why;
    if (card.faults != 0) continue;
    check(a.toMs != ~0ULL, "at the end: " + what);
    check(a.ms() <= kAnswerLaterMs,
          "for " + std::to_string(a.ms()) + " ms " + what);
  }
}

// The Mac has started: the kext, the driver, the framebuffer's first read, the
// kext's first look at OD8, and an administrator who armed the control.
void start() {
  card.init();
  KernelPatcher patcher;
  GPUControl::init();
  sim::runPatcherCallbacks(patcher);
  GPUControl::onLibrary(patcher, 0, sim::libraryAddress(), sim::librarySize(),
                        "AMDRadeonX6000HWLibs");
  reinterpret_cast<uint64_t (*)(void*, void*)>(sim::entryPoint(kPPInitSymbol))(
      card.object, nullptr);
  card.framebufferReads();
  sim::sleepMs(5000);
  check(GPUControl::arm(true) == Reply::Ok, "arm");
  card.calls.clear();
}
// Both kinds held by `c`, the undervolt first.
void holdBoth(Client& c, uint32_t watts = card.model->lowW) {
  check(c.od8(undervolt()) == Reply::Ok, "the undervolt is taken");
  wait(kGap);
  Reply r = watts > card.tableW ? c.raise(watts) : c.set(watts);
  check(r == Reply::Ok, "the power limit is taken while the undervolt is held");
  wait(kGap);
}
bool holdsBoth(const Client& c, uint32_t watts) {
  Status s = c.status();
  return card.limitW == watts && !card.od8Stock() && s.heldW() == watts &&
         s.od8() != 0 && s.flag(kFlagMine) && !s.flag(kFlagOff);
}
// Calls that changed something on the card, since `from`.
std::vector<Card::Call> writes(size_t from) {
  std::vector<Card::Call> w;
  for (size_t i = from; i < card.calls.size(); i++)
    if (card.calls[i].escape == kEscapeSetPackagePowerLimit ||
        card.calls[i].escape == kEscapeOd8Set)
      w.push_back(card.calls[i]);
  return w;
}
bool isLimit(const Card::Call& c) {
  return c.escape == kEscapeSetPackagePowerLimit;
}

// ------------------------------------------------------- the check runner ----
struct Check {
  std::string name;
  std::function<void()> body;
};
std::vector<Check> gChecks;
void add(const std::string& name, std::function<void()> body) {
  gChecks.push_back({name, std::move(body)});
}
// The Mac starts from nothing: see sim::restart.
void newMac() {
  sim::restart("libkextundertest");
  card = Card{};
  gFailed = false;
  gOutput.clear();
}

struct Result {
  bool ran{false};
  bool ok{false};
  std::string output;
};
void writeAll(int fd, const void* p, size_t n) {
  auto at = static_cast<const char*>(p);
  while (n != 0) {
    ssize_t w = write(fd, at, n);
    if (w <= 0) _exit(2);
    at += w;
    n -= static_cast<size_t>(w);
  }
}
bool readAll(int fd, void* p, size_t n) {
  auto at = static_cast<char*>(p);
  while (n != 0) {
    ssize_t r = read(fd, at, n);
    if (r <= 0) return false;
    at += r;
    n -= static_cast<size_t>(r);
  }
  return true;
}
// The checks run in a few processes at once, one after another in each. A
// check that ends its process (the sanitizers, a deadlock, 60 s) counts as
// failed and a new process goes on with the next one.
constexpr size_t kProcesses = 6;
struct Worker {
  pid_t pid{0};
  int fd{-1};
  std::vector<size_t> list;
  size_t next{0};
};
void launch(Worker* w) {
  int p[2];
  if (pipe(p) != 0) exit(2);
  fflush(stdout);
  w->pid = fork();
  if (w->pid < 0) exit(2);
  if (w->pid == 0) {
    close(p[0]);
    for (size_t i = w->next; i < w->list.size(); i++) {
      alarm(60);
      newMac();
      gChecks[w->list[i]].body();
      noRuleBroken();
      alarm(0);  // the wait for whoever reads the results does not count
      uint64_t head[2] = {gFailed ? 0ULL : 1ULL, gOutput.size()};
      writeAll(p[1], head, sizeof(head));
      writeAll(p[1], gOutput.data(), gOutput.size());
      fflush(stdout);
    }
    _exit(0);
  }
  close(p[1]);
  w->fd = p[0];
}
std::vector<Result> runAll(const std::vector<size_t>& which) {
  std::vector<Result> results(gChecks.size());
  std::vector<Worker> workers(which.size() < kProcesses ? 1 : kProcesses);
  for (size_t i = 0; i < which.size(); i++)
    workers[i % workers.size()].list.push_back(which[i]);
  for (Worker& w : workers) launch(&w);
  for (Worker& w : workers)
    while (w.next < w.list.size()) {
      Result& r = results[w.list[w.next++]];
      uint64_t head[2] = {0, 0};
      r.ran = readAll(w.fd, head, sizeof(head));
      if (r.ran) {
        r.ok = head[0] == 1;
        r.output.resize(head[1]);
        readAll(w.fd, r.output.data(), r.output.size());
        continue;
      }
      r.output = "    its process ended: see above\n";
      close(w.fd);
      waitpid(w.pid, nullptr, 0);
      launch(&w);
    }
  for (Worker& w : workers) {
    close(w.fd);
    waitpid(w.pid, nullptr, 0);
  }
  return results;
}

// How many steps `body` takes once the Mac has started and a program connected.
uint64_t countSteps(const std::function<void(Client&)>& body) {
  bool loud = sim::verbose;
  sim::verbose = false;
  newMac();
  start();
  Client c;
  uint64_t from = sim::steps;
  body(c);
  uint64_t n = sim::steps - from;
  newMac();  // no thread is left when the processes are made
  sim::verbose = loud;
  return n;
}
uint64_t ms() { return sim::now() / 1000000; }
// Runs `event` on a thread of its own right after step `at` from now on.
void after(uint64_t at, std::function<void()> event) {
  uint64_t from = sim::steps;
  auto fired = std::make_shared<bool>(false);
  sim::onStep = [from, at, event, fired](uint64_t step, const char*) {
    if (*fired || step - from < at) return;
    *fired = true;
    sim::runNow(sim::spawn("event", event));
  };
}

// ------------------------------------------------------------- the checks ----

void both() {
  add("both held: the undervolt, then a lower limit", [] {
    start();
    Client c;
    holdBoth(c);
    check(holdsBoth(c, 230), "both are on the card and in the status");
    wait(120000, &c);
    check(holdsBoth(c, 230), "both stay for two minutes");
    agrees("held");
    c.release();
    wait(3000);
    backAtStock("after the release");
  });
  add("both held: a lower limit, then the undervolt", [] {
    start();
    Client c;
    check(c.set(230) == Reply::Ok, "the limit is taken");
    wait(kGap);
    check(c.od8(undervolt()) == Reply::Ok,
          "the undervolt is taken while the limit is held");
    check(holdsBoth(c, 230), "both are on the card");
    c.close();
    wait(3000);
    backAtStock("after the program closed");
  });
  add("both held: a raised limit with the undervolt", [] {
    start();
    Client c;
    holdBoth(c, 260);
    check(holdsBoth(c, 260), "both are on the card");
    c.release();
    wait(3000);
    backAtStock("after the release");
  });
  add("both held: writing the OD table drops the limit, the kext sends it "
      "again",
      [] {
        start();
        card.uploadDropsLimit = true;
        Client c;
        check(c.set(230) == Reply::Ok, "the limit is taken");
        wait(kGap);
        check(c.od8(undervolt()) == Reply::Ok, "the undervolt is taken");
        check(holdsBoth(c, 230), "the limit is still 230 W");
        wait(kGap);
        check(c.od8(onlyVolt()) == Reply::Ok, "another one is taken");
        check(holdsBoth(c, 230), "the limit is still 230 W");
      });
  add("both held: the driver sends its own limit with the OD8 call", [] {
    start();
    card.fault = [](const Card::Call& k) {
      return k.escape == kEscapeOd8Set ? Fault::SendsLimit : Fault::None;
    };
    Client c;
    check(c.set(230) == Reply::Ok, "the limit is taken");
    wait(kGap);
    check(c.od8(undervolt()) == Reply::Ok, "the undervolt is taken");
    check(holdsBoth(c, 230), "the limit is still 230 W");
    c.release();
    wait(3000);
    backAtStock("after the release");
  });
  add("one of two goes back, the other stays", [] {
    start();
    Client c;
    holdBoth(c);
    check(c.set(240) == Reply::Ok, "the start-up limit is taken");
    wait(kGap);
    Status s = c.status();
    check(card.limitW == 240 && !card.od8Stock() && s.heldW() == 240 &&
              s.od8() != 0 && s.flag(kFlagMine),
          "only the limit went back");
    check(c.set(230) == Reply::Ok, "the lower limit again");
    wait(kGap);
    check(c.od8(Od8Want{}) == Reply::Ok, "the stock OD8 state is taken");
    wait(kGap);
    s = c.status();
    check(card.limitW == 230 && card.od8Stock() && s.heldW() == 230 &&
              s.od8() == 0 && s.flag(kFlagMine),
          "only OD8 went back");
    c.set(240);
    wait(3000);
    backAtStock("after the last one");
    check(!c.status().flag(kFlagOwned), "nobody holds anything");
  });
  add("both held: the texts and the numbers say so", [] {
    start();
    Client c;
    std::string idle = GPUControl::writeText();
    check(idle == "armed: nothing held", "nothing held: " + idle);
    holdBoth(c);
    std::string w = GPUControl::writeText(), o = GPUControl::od8WriteText();
    check(w.find("armed: a program holds a lower limit") == 0, w);
    check(o == "armed: a program holds a fan, clock or voltage change", o);
    GPUControl::WriteState ws;
    GPUControl::Od8WriteState os;
    GPUControl::writeState(&ws);
    GPUControl::od8WriteState(&os);
    check(ws.heldW == 230 && ws.owned && os.dirty && os.want.voltMV == 1000,
          "WriteState and OD8WriteState");
    check(GPUControl::disarm(false) == Reply::StillApplied,
          "disarm is refused while they are held");
    check(GPUControl::holdsAny(), "holdsAny");
  });
}

// What a program can say, one letter each: a lower limit (P), a raised one
// (R), two OD8 states (U, V), the start-up limit (p), the stock OD8 state (u)
// and release (x). Rules is what must be held after them.
struct Rules {
  uint32_t watts{0};  // 0 = the start-up limit
  int32_t volt{0};    // the OD8 state's voltage, 0 = stock
  void say(char word) {
    switch (word) {
      case 'P':
        watts = card.model->lowW;
        break;
      case 'R':
        watts = card.model->highW;
        break;
      case 'U':
        volt = 1000;
        break;
      case 'V':
        volt = 1025;
        break;
      case 'p':  // the start-up limit: everything, unless OD8 is held as well
        if (watts == 0) volt = 0;
        watts = 0;
        break;
      case 'u':
        if (volt == 0) watts = 0;
        volt = 0;
        break;
      case 'x':
        watts = 0;
        volt = 0;
        break;
      default:
        break;
    }
  }
  // The card and the status are as the rules say.
  bool hold(const Client& c) const {
    Status st = c.status();
    return card.limitW == (watts != 0 ? watts : card.tableW) &&
           card.cur[kOd8GfxVolt] == (volt != 0 ? volt : 1075) &&
           st.heldW() == card.limitW && (st.od8() != 0) == (volt != 0);
  }
};
Reply sayTo(Client& c, char word) {
  switch (word) {
    case 'P':
      return c.set(card.model->lowW);
    case 'R':
      return c.raise(card.model->highW);
    case 'U':
      return c.od8(undervolt());
    case 'V':
      return c.od8(onlyVolt());
    case 'p':
      return c.set(card.tableW);
    case 'u':
      return c.od8(Od8Want{});
    default:
      return c.release();
  }
}
// Every order of asking and giving back, up to `kLength` words long, each
// followed by every way to end.
constexpr int kLength = 4;
void orders() {
  static const std::string words = "PRUVpux";
  for (char first : words)
    for (char second : words)
      add(std::string("every order: ") + first + second + "...", [=] {
        start();
        std::string s = {first, second};
        std::function<void()> more = [&] {
          for (int end = 0; end < 4; end++) {
            Client c;
            Rules rules;
            std::string said;
            for (char word : s) {
              said += word;
              Reply r = sayTo(c, word);
              rules.say(word);
              check(r == Reply::Ok, said + ": refused");
              wait(kGap);
              check(rules.hold(c), said + ": the card is not as asked");
              agrees(said);
            }
            if (end == 0) c.release();
            if (end == 1) c.close();
            if (end == 2) wait(kAliveTimeoutMs + 1000);
            if (end == 3) card.sleepAndWake(60000);
            wait(6000);
            backAtStock(said + ", end " + std::to_string(end));
            if (gFailed) return;
            c.close();
          }
          if (s.size() == kLength) return;
          for (char word : words) {
            s += word;
            more();
            s.pop_back();
            if (gFailed) return;
          }
        };
        more();
      });
}

std::string faultName(Fault f) {
  switch (f) {
    case Fault::Busy:
      return "busy";
    case Fault::NoData:
      return "no data";
    case Fault::Refused:
      return "refused";
    case Fault::Ignored:
      return "ignored";
    case Fault::Wrong:
      return "another value";
    case Fault::Hang:
      return "6 s long";
    default:
      return "none";
  }
}
constexpr uint32_t kAlways = ~0U;

// What goes back first: never the wrong pair on the card on the way.
void order() {
  add("order: a lowered limit goes up only once OD8 is at stock", [] {
    start();
    Client c;
    holdBoth(c);
    size_t from = card.calls.size();
    c.release();
    wait(3000);
    auto w = writes(from);
    check(w.size() == 2 && !isLimit(w[0]) && w[0].stock && isLimit(w[1]) &&
              w[1].watts == 240 && w[1].od8StockBefore,
          "OD8 stock, then 240 W");
  });
  add("order: a raised limit comes down before OD8 goes to stock", [] {
    start();
    Client c;
    holdBoth(c, 260);
    size_t from = card.calls.size();
    c.release();
    wait(3000);
    auto w = writes(from);
    check(w.size() == 2 && isLimit(w[0]) && w[0].watts == 240 &&
              !isLimit(w[1]) && w[1].stock && w[1].limitBefore == 240,
          "240 W, then OD8 stock");
  });
  // A raised limit: the sleep takes it, so the OD8 state wakes up with less
  // power than it had. Both go back after the wake, as always.
  for (bool lost : {false, true})
    for (bool announced : {false, true})
      add(std::string("sleep with both held, a raised limit (OD8 ") +
              (lost ? "lost" : "kept") + " by the card" +
              (announced ? ", announced" : "") + "): both go back once",
          [=] {
            start();
            card.od8LostInSleep = lost;
            card.announced = announced;
            Client c;
            holdBoth(c, 260);
            size_t from = card.calls.size();
            card.sleepAndWake(3600000);
            check(writes(from).empty(), "nothing is sent before the margin");
            wait(4000);
            backAtStock("after the wake");
            auto w = writes(from);
            check(w.size() == 2 && isLimit(w[0]) && !isLimit(w[1]),
                  "one call for each, the limit first");
            check(!c.status().flag(kFlagOwned) && c.alive() == Reply::NotOwner,
                  "the program has to ask again");
            wait(kGap);
            holdBoth(c, 260);
            check(holdsBoth(c, 260), "and gets both again");
          });
}

// 0.10.1: an OD8 state never has more power than was held with it. The card's
// model watches that at every change, in every check of this file; the ones
// here go through what used to break it.
Fault od8Fails(const Card::Call& c) {
  return c.escape == kEscapeOd8Set ? Fault::Refused : Fault::None;
}
// The next `times` calls of `escape` fail.
std::function<Fault(const Card::Call&)> failing(uint32_t escape, Fault f,
                                                uint32_t times) {
  auto left = std::make_shared<uint32_t>(times);
  return [=](const Card::Call& c) {
    if (c.escape != escape || *left == 0) return Fault::None;
    --*left;
    return f;
  };
}
std::string watts(uint32_t w) { return std::to_string(w) + " W"; }
void neverAbove() {
  for (const CardModel* model : {&kOwnersCard, &kOtherCard}) {
    std::string on = std::string(", ") + model->name + " with " +
                     watts(model->tableW) + ", " + watts(model->lowW) + " held";
    auto begin = [=] {
      card.model = model;
      start();
    };
    for (bool announced : {false, true})
      for (bool lost : {false, true})
        add(std::string("a sleep ") +
                (announced ? "that was announced" : "without a word") +
                ": both are back before it" + on +
                (lost ? ", OD8 lost by the card" : ""),
            [=] {
              begin();
              card.od8LostInSleep = lost;
              card.announced = announced;
              Client c;
              holdBoth(c);
              for (int again = 0; again < 3; again++) {
                size_t from = card.calls.size();
                uint64_t before = ms();
                card.sleepAndWake(3600000);
                auto w = writes(from);
                check(!w.empty() && !isLimit(w[0]) && w[0].stock &&
                          w[0].atMs - before < 100,
                      "OD8 went back before the sleep");
                // Without a word there may be no time left for the limit.
                if (announced) check(w.size() == 2, "and the limit too");
                wait(4000);
                backAtStock("after the wake");
                w = writes(from);
                check(
                    w.size() == 2 && isLimit(w[1]) && w[1].watts == card.tableW,
                    "one call for each, the limit last");
                check(c.alive() == Reply::NotOwner,
                      "the program has to ask again");
                wait(kGap);
                holdBoth(c);
                check(holdsBoth(c, model->lowW), "and gets both again");
              }
              check(card.above.empty(), "never above the held limit");
            });
    // The card does not take the stock state in time: then the wake finds the
    // OD8 state with the driver's own limit, and the lower one goes out first,
    // as soon as anything may be sent.
    for (bool announced : {false, true})
      for (uint32_t times : {1u, 2u, 4u, kAlways})
        add("OD8 does not go back before a sleep" +
                std::string(announced ? " that was announced, " : ", ") +
                (times == kAlways ? "never"
                                  : std::to_string(times) + " times") +
                on,
            [=] {
              begin();
              card.announced = announced;
              Client c;
              holdBoth(c);
              auto left = std::make_shared<uint32_t>(times);
              card.fault = [left](const Card::Call& k) {
                if (*left == 0 || od8Fails(k) == Fault::None)
                  return Fault::None;
                if (*left != kAlways) --*left;
                return Fault::Refused;
              };
              card.sleepAndWake(60000);
              size_t from = card.calls.size();
              bool there = !card.od8Stock();
              wait(60000);
              if (there) {
                auto w = writes(from);
                check(!w.empty() && isLimit(w[0]) && w[0].watts == model->lowW,
                      "after the wake the lower limit goes first");
                check(longestAbove() <= kWakeMs,
                      "as soon as it may: " + std::to_string(longestAbove()) +
                          " ms");
              }
              if (times == kAlways) {
                check(card.limitW == model->lowW, "the lower limit stays");
                check(notBack() == (kPartPower | kPartOd8),
                      "and the kext says that both are left");
              } else {
                backAtStock("at the end");
              }
            });
    // The card never takes the stock state: the lower limit stays under it for
    // good, also after the next sleep, until the card takes it after all.
    add("OD8 never goes back: the lower limit stays" + on, [=] {
      begin();
      Client c;
      holdBoth(c);
      card.fault = od8Fails;
      c.close();
      wait(60000);
      auto stays = [&](const std::string& when) {
        Status s = c.status();
        check(card.limitW == model->lowW && s.heldW() == model->lowW,
              when + ": the lower limit is still there");
        check(s.flag(kFlagOff) && s.off() == WriteOff::RevertFailed &&
                  s.flag(kFlagChanged) && notBack() == (kPartPower | kPartOd8),
              when + ": writing is off, and both are what is left");
        size_t calls = card.calls.size();
        wait(600000);
        check(card.calls.size() == calls, when + ": nothing more is sent");
      };
      stays("the way back failed");
      check(card.above.empty(), "never above the held limit");
      for (int i = 0; i < 3; i++) {
        size_t from = card.calls.size();
        card.announced = i == 1;
        card.sleepAndWake(60000);
        wait(10000);
        auto w = writes(from);
        check(!w.empty() && isLimit(w[0]) && w[0].watts == model->lowW,
              "after a wake the lower limit goes first");
        check(longestAbove() <= kWakeMs, "as soon as it may");
        stays("after a sleep");
      }
      card.fault = nullptr;
      card.sleepAndWake(60000);
      wait(10000);
      backAtStock("once the card takes it");
      check(c.status().flag(kFlagOff), "writing stays off");
    });
    add("power off while OD8 does not go back: the lower limit stays" + on,
        [=] {
          begin();
          Client c;
          holdBoth(c);
          card.fault = od8Fails;
          sim::systemMessage(kIOMessageSystemWillPowerOff);
          check(card.limitW == model->lowW, "the lower limit is still there");
          card.stopping = true;
          wait(20000);
        });
    // The other ways to lose the limit under an OD8 state.
    for (bool same : {true, false})
      add(std::string("the driver starts again, OD8 stays, ") +
              (same ? "the same" : "a new") + " object" + on,
          [=] {
            begin();
            card.od8KeptInRestart = true;
            Client c;
            holdBoth(c);
            size_t from = card.calls.size();
            card.restartDriver(same);
            wait(10000);
            auto w = writes(from);
            check(w.size() == 3 && isLimit(w[0]) && w[0].watts == model->lowW &&
                      !isLimit(w[1]) && w[1].stock && isLimit(w[2]) &&
                      w[2].watts == card.tableW && w[2].od8StockBefore,
                  "the lower limit, OD8 stock, the start-up limit");
            backAtStock("at the end");
          });
    for (Fault f : {Fault::Refused, Fault::Ignored, Fault::Wrong, Fault::Busy})
      add("the OD8 call drops the limit and does not take: " + faultName(f) +
              on,
          [=] {
            begin();
            card.uploadDropsLimit = true;
            Client c;
            holdBoth(c);
            card.fault = [f](const Card::Call& k) {
              return k.escape == kEscapeOd8Set ? f : Fault::None;
            };
            c.release();
            wait(60000);
            check(card.limitW == model->lowW && !card.od8Stock(),
                  "the lower limit is there again");
            check(longestAbove() <= kUploadMs,
                  "right after each call: " + std::to_string(longestAbove()) +
                      " ms");
          });
    // The lower limit is lost and its first call finds the card busy. OD8 is
    // tried all the same; its call fails, so the limit is still what matters
    // and gets another try right then, not half a second later.
    for (uint32_t busy : {kEscapeIsGPUAccessible, kEscapeSetPackagePowerLimit})
      add("the lower limit is lost, busy once, and OD8 does not go back (" +
              std::string(busy == kEscapeIsGPUAccessible ? "the GPU check"
                                                         : "the limit") +
              ")" + on,
          [=] {
            begin();
            card.od8KeptInRestart = true;
            Client c;
            holdBoth(c);
            size_t from = card.calls.size();
            auto once = failing(busy, Fault::Busy, 1);
            card.fault = [once](const Card::Call& k) {
              return od8Fails(k) != Fault::None ? Fault::Refused : once(k);
            };
            card.restartDriver(true);
            wait(10000);
            uint64_t failed = 0, again = 0;
            for (auto& w : writes(from)) {
              if (!isLimit(w) && failed == 0) failed = w.atMs;
              if (isLimit(w) && w.fault == Fault::None && failed != 0 &&
                  again == 0)
                again = w.atMs;
            }
            check(failed != 0 && again != 0 && again - failed < 50,
                  "the limit goes out right after the OD8 call: " +
                      std::to_string(again - failed) + " ms");
            check(card.limitW == model->lowW && !card.od8Stock(),
                  "the lower limit is there again");
          });
    // Asked for by the program: allowed, and the way back then knows it.
    add("the program itself asks for the start-up limit under an OD8 state" +
            on,
        [=] {
          begin();
          Client c;
          holdBoth(c);
          check(c.set(card.tableW) == Reply::Ok, "taken");
          size_t from = card.calls.size();
          card.sleepAndWake(60000);
          wait(5000);
          auto w = writes(from);
          check(w.size() == 1 && w[0].stock && w[0].atMs > ms() - 6000,
                "one kind alone goes back after the wake, as always");
          backAtStock("at the end");
        });
  }
  add("a sleep is announced: what programs hear until it comes", [] {
    start();
    Client c, other;
    holdBoth(c);
    sim::systemMessage(kIOMessageSystemWillSleep);
    sim::sleepMs(10);
    backAtStock("once it was announced");
    check(c.alive() == Reply::NotOwner, "the hold is gone");
    Status s = c.status();
    check(s.flag(kFlagSleeping) && !s.flag(kFlagOff) && s.flag(kFlagArmed),
          "the Mac is going to sleep, that is why");
    wait(kGap);
    check(c.set(230) == Reply::Sleeping &&
              c.od8(undervolt()) == Reply::Sleeping &&
              other.set(230) == Reply::Sleeping,
          "nothing is taken until then");
    check(c.release() == Reply::Ok, "giving back is always fine");
    card.sleepAndWake(60000);
    wait(6000);
    check(!c.status().flag(kFlagSleeping), "after the wake");
    holdBoth(c);
    check(holdsBoth(c, 230), "both are taken again");
  });
  add("a sleep is announced and never comes: taken again after 30 s", [] {
    start();
    Client c;
    holdBoth(c);
    sim::systemMessage(kIOMessageSystemWillSleep);
    wait(kSleepNearMs - 1000);
    check(c.status().flag(kFlagSleeping), "not yet");
    wait(1100);
    check(!c.status().flag(kFlagSleeping), "now");
    holdBoth(c);
    check(holdsBoth(c, 230), "both are taken again");
  });
  for (const char* words : {"", "P", "R", "U", "UR"})
    add(std::string("a sleep is announced: no time and no call, held: ") +
            (*words != 0 ? words : "nothing"),
        [=] {
          start();
          Client c;
          Rules rules;
          for (const char* w = words; *w != 0; w++) {
            sayTo(c, *w);
            rules.say(*w);
            wait(kGap);
          }
          size_t calls = card.calls.size();
          uint64_t before = ms();
          sim::systemMessage(kIOMessageSystemWillSleep);
          check(ms() == before && card.calls.size() == calls, "nothing");
          sim::sleepMs(1000);
          check(card.calls.size() == calls && rules.hold(c), "still held");
        });
  // A card that does not answer holds the sleep up for as long as the header
  // says, and no longer.
  for (bool announced : {false, true})
    add(std::string("a sleep with a card that hangs waits so long at most") +
            (announced ? ", announced" : ""),
        [=] {
          start();
          Client c;
          holdBoth(c);
          card.fault = [](const Card::Call&) { return Fault::Hang; };
          uint64_t before = ms();
          if (announced) {
            sim::systemMessage(kIOMessageSystemWillSleep);
            check(ms() - before <= kPowerOffWaitMs + 20, "announced: 1 s");
            before = ms();
          }
          uint64_t slept = 0;
          auto* t = sim::spawn("sleep", [&] {
            reinterpret_cast<uint64_t (*)(void*)>(
                sim::entryPoint(kSleepSymbol))(card.object);
            slept = ms() - before;
          });
          sim::join(t);
          check(slept <= kPowerOffWaitMs + kSleepWaitMs + 50,
                "at the driver's sleep: 4 s, took " + std::to_string(slept));
          card.stopping = true;
          card.broken.clear();  // the hung call ends inside the sleep
        });
}

// 0.10.2: the driver sends a limit of its own while programs hold something.
void driversLimit() {
  for (const CardModel* model : {&kOwnersCard, &kOtherCard}) {
    const uint32_t low = model->lowW, high = model->highW,
                   stock = model->tableW;
    std::string on = std::string(", ") + model->name;
    auto begin = [=] {
      card.model = model;
      start();
    };
    auto quick = [] {
      check(longestAbove() <= kAnswerMs,
            "at once: " + std::to_string(longestAbove()) + " ms");
    };
    // The same for a driver that insists: the pace, and the answer itself.
    auto paced = [] {
      check(longestAbove() <= kOutdonePaceMs + kAnswerMs,
            "at the pace: " + std::to_string(longestAbove()) + " ms");
    };
    // What is held, what the driver sends, and what the card has afterwards.
    struct Case {
      const char* words;
      uint32_t sent, then;
    };
    for (const Case& k :
         {Case{"UP", stock, low}, Case{"UP", high, low}, Case{"PU", stock, low},
          Case{"V", high, stock}, Case{"UR", high + 10, high}})
      add(std::string("the driver sends a higher limit: ") + k.words + ", " +
              watts(k.sent) + on,
          [=] {
            begin();
            Client c;
            Rules rules;
            for (const char* w = k.words; *w != 0; w++) {
              check(sayTo(c, *w) == Reply::Ok, "taken");
              rules.say(*w);
              wait(kGap);
            }
            // As often as it likes, as long as it leaves a minute in between.
            for (int i = 0; i < 6; i++) {
              size_t from = card.calls.size();
              card.driverSends(k.sent);
              wait(100, &c);
              auto w = writes(from);
              check(w.size() == 1 && isLimit(w[0]) && w[0].watts == k.then,
                    "one call, the held limit");
              check(rules.hold(c) && c.status().flag(kFlagMine) &&
                        !c.status().flag(kFlagOff),
                    "all is held as before");
              wait(kOutdoneCalmMs, &c);
            }
            quick();
            c.release();
            wait(3000);
            backAtStock("after the release");
          });
    // macOS may be cooling the card: a limit that is not above the held one is
    // not touched. And with no OD8 state nothing is anybody's business.
    for (const Case& k :
         {Case{"UP", low - 50, 0}, Case{"UP", low, 0}, Case{"V", stock, 0},
          Case{"V", low, 0}, Case{"UR", stock, 0}, Case{"P", stock, 0},
          Case{"P", high, 0}, Case{"R", high + 10, 0}, Case{"", high, 0}})
      add(std::string("the driver sends a limit that is left alone: held ") +
              (*k.words != 0 ? k.words : "nothing") + ", " + watts(k.sent) + on,
          [=] {
            begin();
            Client c;
            for (const char* w = k.words; *w != 0; w++) {
              sayTo(c, *w);
              wait(kGap);
            }
            size_t calls = card.calls.size();
            uint64_t woke = sim::wakeups("worker");
            for (int i = 0; i < 20; i++) card.driverSends(k.sent);
            sim::sleepMs(500);
            check(card.calls.size() == calls, "no call");
            // The watchdog has its own second.
            check(sim::wakeups("worker") - woke <= 1, "nobody wakes for it");
            check(card.limitW == k.sent, "the card has the driver's");
          });
    // setPowerTuneLimit takes no lock: the driver's can overtake the kext's.
    add("the driver sends a higher limit while the kext sends the held one" +
            on,
        [=] {
          begin();
          Client c;
          holdBoth(c);
          card.duringW = stock;
          size_t from = card.calls.size();
          card.driverSends(stock);
          wait(100, &c);
          check(holdsBoth(c, low), "held as before");
          check(writes(from).size() == 2, "one more call for the second one");
        });
    add("the driver sends a higher limit while OD8 waits to go back" + on, [=] {
      begin();
      Client c;
      holdBoth(c);
      card.fault = failing(kEscapeOd8Set, Fault::NoData, 3);
      c.release();
      wait(100);
      size_t from = card.calls.size();
      card.driverSends(stock);
      wait(kRevertRetryMs - 50);
      check(card.limitW == low && !card.od8Stock() && isLimit(writes(from)[0]),
            "the next try starts with the held limit");
      wait(5000);
      backAtStock("at the end");
    });
    // The driver has the last word each time: what is held stays, and the kext
    // answers at its own pace.
    for (const char* words : {"UP", "V", "UR"})
      add(std::string("the driver insists on a higher limit: ") + words + on,
          [=] {
            begin();
            Client c;
            Rules rules;
            for (const char* w = words; *w != 0; w++) {
              sayTo(c, *w);
              rules.say(*w);
              wait(kGap);
            }
            size_t from = card.calls.size();
            card.insistsW = high + 10;
            card.driverSends(high + 10);
            wait(10000, &c);
            auto w = writes(from);
            size_t limits = 0;
            for (auto& k : w) limits += isLimit(k);
            check(w.size() == limits, "only limits: the undervolt stays");
            check(limits > kOutdoneTimes + 5 &&
                      limits <= kOutdoneTimes + 1 + 10000 / kOutdonePaceMs,
                  "some at once, then at the pace: " + std::to_string(limits));
            check(c.status().flag(kFlagMine) && !c.status().flag(kFlagOff) &&
                      c.alive() == Reply::Ok,
                  "the program has what it asked for");
            card.insistsW = 0;
            wait(2 * kOutdonePaceMs, &c);
            check(rules.hold(c), "the held limit is on the card again");
            from = card.calls.size();
            wait(20000, &c);
            check(writes(from).empty(), "and that is the end of it");
            paced();
            c.release();
            wait(3000);
            backAtStock("after the release");
          });
    // Another undervolt while an answer waits: the held limit goes out first.
    add("the driver insists and the program changes its undervolt" + on, [=] {
      begin();
      Client c;
      holdBoth(c);
      card.insistsW = stock;
      card.driverSends(stock);
      wait(3000, &c);
      card.insistsW = 0;
      wait(20, &c);
      size_t from = card.calls.size();
      check(c.od8(onlyVolt()) == Reply::Ok, "the other one is taken");
      auto w = writes(from);
      check(w.size() >= 2 && isLimit(w[0]) && w[0].watts == low &&
                !isLimit(w[1]),
            "the limit, then the undervolt");
      wait(3000, &c);
      check(holdsBoth(c, low), "both are held");
    });
    // Given back while an answer waits.
    add("the driver insists and the program gives everything back" + on, [=] {
      begin();
      Client c;
      holdBoth(c);
      card.insistsW = stock;
      card.driverSends(stock);
      wait(3500, &c);
      card.insistsW = 0;
      c.release();
      wait(5000);
      backAtStock("after the release");
      paced();
      size_t from = card.calls.size();
      wait(60000);
      check(writes(from).empty(), "no answer comes late");
    });
    // Writing is off with an OD8 state that never went back.
    for (bool insists : {false, true})
      add(std::string("the driver sends a higher limit after OD8 did not go "
                      "back") +
              (insists ? ", and insists" : "") + on,
          [=] {
            begin();
            Client c;
            holdBoth(c);
            card.fault = od8Fails;
            c.close();
            wait(60000);
            card.insistsW = insists ? stock : 0;
            card.driverSends(stock);
            wait(20000);
            size_t calls = card.calls.size();
            wait(600000);
            check(card.calls.size() == calls, "nothing more is sent");
            if (insists) {
              card.insistsW = 0;
              card.driverSends(stock);
              wait(5000);
            }
            check(card.limitW == low, "the lower limit is there again");
            check(notBack() == (kPartPower | kPartOd8), "and both are left");
          });
    // The driver thinks again before the kext got its answer through: a limit
    // that is not above the held one is macOS cooling the card, and it stays.
    for (uint32_t then : {low - 50, low})
      add("the driver sends a higher limit, and " + watts(then) +
              " while the card is busy" + on,
          [=] {
            begin();
            Client c;
            holdBoth(c);
            card.fault = failing(kEscapeIsGPUAccessible, Fault::Busy, 3);
            size_t from = card.calls.size();
            card.driverSends(stock);
            wait(30, &c);
            card.driverSends(then);
            wait(3000, &c);
            check(writes(from).empty(), "nothing is sent over it");
            check(card.limitW == then, "the card has the driver's last one");
            check(c.status().flag(kFlagMine) && !c.status().flag(kFlagOff),
                  "all is held as before");
            card.driverSends(high);
            wait(100, &c);
            check(holdsBoth(c, low), "a higher one is answered as always");
          });
    // The put-back itself meets a card that is busy for a while, for good, or
    // that does not take it.
    for (uint32_t times : {1u, 5u, 24u, 28u})
      add("the driver sends a higher limit, the card is busy " +
              std::to_string(times) + " more times" + on,
          [=] {
            begin();
            Client c;
            holdBoth(c);
            card.fault = failing(kEscapeIsGPUAccessible, Fault::Busy, times);
            card.driverSends(stock);
            wait(4000);
            if (times < kOutdoneTries)
              check(holdsBoth(c, low), "held as before");
            else
              backAtStock("let go");
            check(!c.status().flag(kFlagOff), "writing stays open");
          });
    for (Fault f : {Fault::Refused, Fault::Ignored, Fault::Wrong})
      add("the driver sends a higher limit, the kext's is not taken: " +
              faultName(f) + on,
          [=] {
            begin();
            Client c;
            holdBoth(c);
            card.fault = failing(kEscapeSetPackagePowerLimit, f, 1);
            card.driverSends(stock);
            wait(4000);
            backAtStock("all is back");
            check(c.status().off() == WriteOff::SendFailed,
                  "writing is off, for that reason");
          });
    // The driver's higher limit was there before the undervolt.
    for (const char* words : {"PU", "V"})
      add(std::string("the driver sent a higher limit before the undervolt: ") +
              words + on,
          [=] {
            begin();
            Client c;
            Rules rules;
            for (const char* w = words; *w != 0; w++) {
              if (w[1] == 0) card.driverSends(high);
              wait(kGap);
              check(sayTo(c, *w) == Reply::Ok, "taken");
              rules.say(*w);
            }
            wait(kGap);
            check(rules.hold(c), "held, with its own limit");
            check(card.above.empty(), "never above the held limit");
          });
    for (uint32_t escape : {kEscapeOd8Initial, kEscapeOd8Current})
      for (Fault f : {Fault::Refused, Fault::NoData})
        add("one OD8 read does not work: " + std::to_string(escape) + " " +
                faultName(f) + on,
            [=] {
              begin();
              Client c;
              card.fault = failing(escape, f, 1);
              check(c.od8(onlyVolt()) != Reply::Ok, "not taken");
              wait(kGap);
              check(c.od8(onlyVolt()) == Reply::Ok, "the next one is");
            });
    // The driver wants less than what is held: macOS keeps the card cooler, so
    // that is what goes out until it asks for more again.
    for (bool drops : {false, true})
      for (const char* words : {"P", "R", "U", "PU", "UP", "RU", "UR"})
        for (uint32_t cool : {low - 53, low - 30}) {
          std::string name =
              std::string("the driver wants ") + watts(cool) +
              (drops ? ", the OD8 call drops the limit: " : ": ") + words + on;
          auto hold = [=](Client& c, Rules& rules) {
            card.uploadDropsLimit = drops;
            for (const char* w = words; *w != 0; w++) {
              check(sayTo(c, *w) == Reply::Ok, "taken");
              rules.say(*w);
              wait(kGap, &c);
            }
          };
          auto cooler = [=](const std::string& when) {
            check(card.limitW == cool,
                  when + ": the card has " + watts(card.limitW));
          };
          add(name + ", then changes", [=] {
            begin();
            Client c;
            Rules rules;
            hold(c, rules);
            card.driverSends(cool);
            wait(kGap, &c);
            cooler("at once");
            for (char w : {'V', 'P', 'U', 'R', 'V', 'p', 'u', 'P', 'R'}) {
              check(sayTo(c, w) == Reply::Ok, std::string("taken: ") + w);
              rules.say(w);
              wait(kGap, &c);
              cooler(std::string("after ") + w);
            }
            c.release();
            wait(5000);
            cooler("after the release");
            check(card.od8Stock() && !c.status().flag(kFlagChanged),
                  "the kext has nothing on the card");
            card.driverSends(stock);
            wait(1000);
            backAtStock("the driver took it back");
          });
          add(name + ", then raises it again", [=] {
            begin();
            Client c;
            Rules rules;
            hold(c, rules);
            card.driverSends(cool);
            wait(kGap, &c);
            check(sayTo(c, words[0]) == Reply::Ok, "the same again");
            wait(kGap, &c);
            cooler("the same again");
            card.driverSends(cool + 10);
            wait(kGap, &c);
            check(card.limitW == cool + 10, "a little more is left alone");
            card.driverSends(high + 10);
            wait(kGap, &c);
            // Without an OD8 state nobody minds a higher one, as always.
            if (rules.volt == 0) {
              check(card.limitW == high + 10, "a higher one is left alone");
              check(sayTo(c, 'V') == Reply::Ok, "an OD8 state");
              rules.say('V');
              wait(kGap, &c);
            }
            check(rules.hold(c),
                  "what is held counts again: " + watts(card.limitW));
            size_t calls = card.calls.size();
            wait(60000, &c);
            check(card.calls.size() == calls, "and nothing more is sent");
          });
          // The start-up limit is the driver's "as usual", or it does not want
          // the raised one: the cooler side, until a program asks again.
          add(name + ", then sends the start-up one", [=] {
            begin();
            Client c;
            Rules rules;
            hold(c, rules);
            card.driverSends(cool);
            wait(kGap, &c);
            card.driverSends(stock);
            wait(kGap, &c);
            uint32_t want = rules.watts == low ? low : stock;
            if (rules.volt != 0)
              check(card.limitW == want, "the card has " + watts(card.limitW));
            check(sayTo(c, 'V') == Reply::Ok, "an OD8 state");
            wait(kGap, &c);
            check(card.limitW == want, "OD8 brings no raise back");
            check(sayTo(c, 'R') == Reply::Ok, "a raise");
            wait(kGap, &c);
            check(card.limitW == high, "asked for again it is there");
            check(sayTo(c, 'U') == Reply::Ok, "another OD8 state");
            wait(kGap, &c);
            check(card.limitW == high, "and it stays");
          });
          for (int how = 0; how < 3; how++)
            add(name + ", then " +
                    (how == 0   ? "a sleep"
                     : how == 1 ? "a new start of the driver"
                                : "a reset nobody told of"),
                [=] {
                  begin();
                  Client c;
                  Rules rules;
                  hold(c, rules);
                  card.driverSends(cool);
                  wait(kGap, &c);
                  if (how == 0) card.sleepAndWake(60000);
                  if (how == 1) card.restartDriver(true);
                  if (how == 2) {
                    card.toStock();
                    card.wantsW = 0;
                    card.framebufferReads();
                  }
                  wait(8000);
                  if (how != 2) backAtStock("after it");
                  c.release();
                  wait(8000);
                  backAtStock("after the release");
                  Client again;
                  check(sayTo(again, 'P') == Reply::Ok, "the lower limit");
                  wait(kGap);
                  check(card.limitW == low, "the old one is forgotten");
                  check(sayTo(again, 'R') == Reply::Ok, "a raise");
                  wait(kGap);
                  check(card.limitW == high, "the raise too");
                });
          // Its limit while the kext's own is on its way.
          add(name + ", during a limit of the kext", [=] {
            begin();
            Client c;
            Rules rules;
            hold(c, rules);
            card.duringW = cool;
            check(sayTo(c, 'P') == Reply::Ok, "a lower limit");
            wait(kGap, &c);
            cooler("both at once");
          });
        }
    // A change of the power source: the driver sends what the card has once
    // more. That is the kext's own number, not a wish of the driver.
    for (const char* words : {"P", "R", "UP", "UR", "PUR"})
      add(std::string("the driver repeats the kext's limit: ") + words + on,
          [=] {
            begin();
            Client c;
            for (const char* w = words; *w != 0; w++) {
              check(sayTo(c, *w) == Reply::Ok, "taken");
              wait(kGap, &c);
            }
            uint32_t held = card.limitW;
            for (int i = 0; i < 2; i++) {
              card.powerSourceChanges();
              wait(kGap, &c);
            }
            check(card.limitW == held, "nothing changed");
            for (char w : {'R', 'P', 'R'}) {
              check(sayTo(c, w) == Reply::Ok, std::string("taken: ") + w);
              wait(kGap, &c);
              check(card.limitW == (w == 'R' ? high : low),
                    std::string("after ") + w + " the card has " +
                        watts(card.limitW));
              card.powerSourceChanges();
              wait(kGap, &c);
            }
            c.release();
            wait(5000);
            backAtStock("after the release");
          });
    // The driver's limit crosses the kext's and is on the card first, and the
    // card is busy when the kext sends again: the kext's own is there.
    for (const char* words : {"R", "UR", "UPR", "VP"})
      add(std::string(
              "the card is busy after a limit of the driver crossed: ") +
              words + on,
          [=] {
            begin();
            Client c;
            size_t last = std::string(words).size() - 1;
            for (size_t i = 0; i < last; i++) {
              check(sayTo(c, words[i]) == Reply::Ok, "taken");
              wait(kGap, &c);
            }
            card.duringW = low - 53;
            card.duringFirst = true;
            uint32_t seen = 0;
            card.fault = [seen](const Card::Call& k) mutable {
              return isLimit(k) && ++seen == 2 ? Fault::Busy : Fault::None;
            };
            check(sayTo(c, words[last]) == Reply::Busy, "busy");
            wait(5000, &c);
            check(card.limitW == low - 53,
                  "the card has " + watts(card.limitW));
            check(card.od8Stock() && !c.status().flag(kFlagChanged) &&
                      !c.status().flag(kFlagOff),
                  "all of it went back");
          });
    add("the driver sends a higher limit while a sleep comes" + on, [=] {
      begin();
      Client c;
      holdBoth(c);
      card.driverSends(stock);
      card.sleepAndWake(60000);
      wait(10000);
      backAtStock("after the wake");
      check(!c.status().flag(kFlagOff), "writing stays open");
    });
  }
}

// An event right after every single step of the kext, while a program takes
// `words`, holds each for 2 s and gives everything back.
enum class Then { Open, Off, Gone };  // how writing is left by the event
struct Event {
  const char* name;
  std::function<void(Client&)> run;
  Then then;
};
const std::vector<Event>& events() {
  static const std::vector<Event> all = {
      {"the program dies", [](Client& c) { c.close(); }, Then::Open},
      {"the program gives up", [](Client& c) { c.release(); }, Then::Open},
      {"a sleep", [](Client&) { card.sleepAndWake(60000); }, Then::Open},
      {"a sleep that was announced",
       [](Client&) {
         card.announced = true;
         card.sleepAndWake(60000);
       },
       Then::Open},
      {"a sleep announced just before",
       [](Client&) {
         card.announced = true;
         card.announcedMs = 1;
         card.sleepAndWake(60000);
       },
       Then::Open},
      {"a sleep is announced and never comes",
       [](Client&) { sim::systemMessage(kIOMessageSystemWillSleep); },
       Then::Open},
      {"the driver starts again and OD8 stays",
       [](Client&) {
         card.od8KeptInRestart = true;
         card.restartDriver(true);
       },
       Then::Open},
      {"two sleeps in a row",
       [](Client&) {
         card.sleepAndWake(1000);
         sim::sleepMs(700);
         card.sleepAndWake(1000);
       },
       Then::Open},
      {"another program's limit", [](Client&) { (new Client)->set(230); },
       Then::Open},
      {"another program's undervolt",
       [](Client&) { (new Client)->od8(onlyVolt()); }, Then::Open},
      {"the driver sends its start-up limit",
       [](Client&) { card.driverSends(card.tableW); }, Then::Open},
      {"the driver sends a higher limit",
       [](Client&) { card.driverSends(card.model->highW + 10); }, Then::Open},
      {"the driver sends a lower limit and takes it back",
       [](Client&) {
         card.driverSends(100);
         sim::sleepMs(3000);
         card.driverSends(card.tableW);
       },
       Then::Open},
      {"the driver starts again", [](Client&) { card.restartDriver(true); },
       Then::Open},
      {"the driver starts again with a new object",
       [](Client&) { card.restartDriver(false); }, Then::Off},
      {"the Mac powers off",
       [](Client&) {
         uint64_t before = ms();
         sim::systemMessage(kIOMessageSystemWillPowerOff);
         check(card.stock(), "power off: the card is at stock");
         check(ms() - before <= kPowerOffWaitMs,
               "power off: it does not wait longer than it says");
         sim::sleepMs(10);  // a call that ran already may end
         card.stopping = true;
       },
       Then::Gone},
      {"the GPU goes away",
       [](Client&) {
         sim::gpuMessage(kIOMessageServiceIsTerminated);
         card.stopping = true;
       },
       Then::Gone},
  };
  return all;
}
void takeHoldGiveBack(Client& c, const std::string& words) {
  for (char word : words) {
    sayTo(c, word);
    wait(kGap);
  }
  c.release();
  wait(2000);
}
void anyMoment(const std::string& name, const std::string& words) {
  uint64_t n = countSteps([&words](Client& c) { takeHoldGiveBack(c, words); });
  for (const Event& e : events())
    for (uint64_t at = 1; at <= n; at++)
      add(name + ", " + words + ", after step " + std::to_string(at) + " of " +
              std::to_string(n) + ": " + e.name,
          [=, &e] {
            start();
            auto* c = new Client;
            after(at, [&e, c] { e.run(*c); });
            takeHoldGiveBack(*c, words);
            sim::onStep = nullptr;
            // Whoever still holds something says nothing more.
            wait(70000);
            wait(kAliveTimeoutMs + 5000);
            if (e.then == Then::Gone) return;
            backAtStock("at the end");
            check(c->status().flag(kFlagOff) == (e.then == Then::Off),
                  "writing is still open");
            if (e.then == Then::Off) return;
            Client again;
            Rules rules;
            for (char word : words) {
              wait(kGap);
              check(sayTo(again, word) == Reply::Ok, "taken again");
              rules.say(word);
            }
            check(rules.hold(again), "held again");
          });
}

void faults() {
  const Fault kinds[] = {Fault::Busy,    Fault::NoData, Fault::Refused,
                         Fault::Ignored, Fault::Wrong,  Fault::Hang};
  struct Target {
    uint32_t escape;
    const char* name;
  };
  const Target targets[] = {{kEscapeIsGPUAccessible, "the GPU check"},
                            {kEscapeSetPackagePowerLimit, "the limit"},
                            {kEscapeOd8Set, "the OD8 call"},
                            {kEscapeOd8Current, "the OD8 read"}};
  for (const Target& t : targets)
    for (Fault f : kinds) {
      if (t.escape != kEscapeSetPackagePowerLimit &&
          t.escape != kEscapeOd8Set &&
          (f == Fault::Refused || f == Fault::Ignored || f == Fault::Wrong))
        continue;  // reads change nothing
      for (uint32_t times : {1u, 2u, 3u}) {
        std::string name = std::string(t.name) + " " + faultName(f) + ", " +
                           std::to_string(times) + " in a row";
        for (uint32_t watts : {230u, 260u}) {
          std::string w = ", " + std::to_string(watts) + " W";
          add("fails while the second one is asked: " + name + w, [=] {
            start();
            Client c;
            check(c.od8(undervolt()) == Reply::Ok, "the undervolt");
            wait(kGap);
            card.fault = failing(t.escape, f, times);
            Reply r = watts > 240 ? c.raise(watts) : c.set(watts);
            Status s = c.status();
            if (r == Reply::Failed)
              check(s.flag(kFlagOff) && s.v[kStWriteOff] != 0,
                    "failed: writing is off and says why");
            wait(8000);
            s = c.status();
            if (r == Reply::Ok)
              check(holdsBoth(c, watts), "answered ok, so both are held");
            agrees("after the call");
            c.release();
            wait(40000);
            card.fault = nullptr;
            backAtStock("at the end");
          });
          add("fails while OD8 is asked under a held limit: " + name + w, [=] {
            start();
            Client c;
            check((watts > 240 ? c.raise(watts) : c.set(watts)) == Reply::Ok,
                  "the limit");
            wait(kGap);
            card.fault = failing(t.escape, f, times);
            Reply r = c.od8(undervolt());
            if (r == Reply::Failed)
              check(c.status().flag(kFlagOff), "failed: writing is off");
            wait(8000);
            if (r == Reply::Ok)
              check(holdsBoth(c, watts), "answered ok, so both are held");
            agrees("after the call");
            c.release();
            wait(40000);
            backAtStock("at the end");
          });
          for (bool limit : {true, false})
            add("fails while one of two goes back: " +
                    std::string(limit ? "240 W asked, " : "stock OD8 asked, ") +
                    name + w,
                [=] {
                  start();
                  Client c;
                  holdBoth(c, watts);
                  card.fault = failing(t.escape, f, times);
                  Reply r = limit ? c.set(240) : c.od8(Od8Want{});
                  wait(40000, &c);
                  agrees("after the answer");
                  if (r == Reply::Ok)
                    check((limit ? card.limitW == 240 && !card.od8Stock()
                                 : card.limitW == watts && card.od8Stock()) ||
                              card.stock(),
                          "ok: that one is back");
                  c.release();
                  wait(40000);
                  backAtStock("at the end");
                });
          add("fails on the way back: " + name + w, [=] {
            start();
            Client c;
            holdBoth(c, watts);
            card.fault = failing(t.escape, f, times);
            c.close();
            wait(40000);
            backAtStock("at the end");
          });
          add("fails on the way back after a sleep: " + name + w, [=] {
            start();
            Client c;
            holdBoth(c, watts);
            card.fault = failing(t.escape, f, times);
            card.sleepAndWake(60000);
            wait(40000);
            backAtStock("at the end");
          });
        }
      }
    }
  // For good: the other one still goes back, and the kext says what is left.
  for (Fault f : {Fault::Busy, Fault::Refused, Fault::Ignored, Fault::Wrong})
    for (uint32_t watts : {230u, 260u}) {
      std::string w = faultName(f) + ", " + std::to_string(watts) + " W";
      add("the limit never goes back: " + w, [=] {
        start();
        Client c;
        holdBoth(c, watts);
        card.fault = failing(kEscapeSetPackagePowerLimit, f, kAlways);
        c.close();
        wait(60000);
        Status s = c.status();
        check(card.od8Stock() && s.od8() == 0, "OD8 is at stock all the same");
        check(s.flag(kFlagOff) && s.off() == WriteOff::RevertFailed &&
                  s.flag(kFlagChanged) && notBack() == kPartPower,
              "writing is off, for that reason, and the limit is what is left");
        size_t calls = card.calls.size();
        wait(600000);
        check(card.calls.size() == calls, "nothing more is sent");
      });
      add("OD8 never goes back: " + w, [=] {
        start();
        Client c;
        holdBoth(c, watts);
        card.fault = failing(kEscapeOd8Set, f, kAlways);
        c.close();
        wait(60000);
        Status s = c.status();
        // A raised limit comes down all the same; a lower one stays (0.10.1).
        bool lower = watts < 240;
        check(card.limitW == (lower ? watts : 240) && s.heldW() == card.limitW,
              "the limit is the start-up one, or the lower one");
        check(s.flag(kFlagOff) && s.off() == WriteOff::RevertFailed &&
                  s.flag(kFlagChanged) &&
                  notBack() == (lower ? kPartPower | kPartOd8 : +kPartOd8),
              "writing is off, for that reason, and says what is left");
        size_t calls = card.calls.size();
        wait(600000);
        check(card.calls.size() == calls, "nothing more is sent");
      });
    }
  add("busy while OD8 is held: nothing was sent, so the undervolt stays", [] {
    start();
    Client c;
    check(c.od8(undervolt()) == Reply::Ok, "the undervolt");
    wait(kGap);
    card.fault = failing(kEscapeSetPackagePowerLimit, Fault::Busy, 1);
    check(c.set(230) == Reply::Busy, "busy");
    wait(3000);
    Status s = c.status();
    check(!card.od8Stock() && s.od8() != 0 && s.flag(kFlagMine),
          "the undervolt is still held");
    check(c.set(230) == Reply::Ok, "and the next try works");
    check(holdsBoth(c, 230), "both are held");
  });
}

// One kind alone, the way every program before 0.10.0 uses it.
void alone() {
  const Fault kinds[] = {Fault::Busy,    Fault::NoData, Fault::Refused,
                         Fault::Ignored, Fault::Wrong,  Fault::Hang};
  struct Kind {
    char word;
    const char* name;
    std::vector<uint32_t> escapes;
  };
  const Kind all[] = {
      {'P', "230 W", {kEscapeIsGPUAccessible, kEscapeSetPackagePowerLimit}},
      {'R', "260 W", {kEscapeIsGPUAccessible, kEscapeSetPackagePowerLimit}},
      {'U', "undervolt", {kEscapeOd8Initial, kEscapeOd8Current, kEscapeOd8Set}},
  };
  for (const Kind& k : all)
    for (uint32_t escape : k.escapes)
      for (Fault f : kinds) {
        bool write =
            escape == kEscapeSetPackagePowerLimit || escape == kEscapeOd8Set;
        if (!write && f != Fault::Busy && f != Fault::NoData) continue;
        for (uint32_t times : {1u, 2u, 3u}) {
          char hex[8];
          snprintf(hex, sizeof(hex), "0x%x", escape);
          std::string what = std::string(k.name) + ", " + hex + " " +
                             faultName(f) + ", " + std::to_string(times) +
                             " in a row";
          for (int how = 0; how < 2; how++)
            add(std::string("one kind, a way back that fails") +
                    (how == 0 ? "" : " after a sleep") + ": " + what,
                [=] {
                  start();
                  Client c;
                  check(sayTo(c, k.word) == Reply::Ok, "taken");
                  wait(kGap);
                  card.fault = failing(escape, f, times);
                  if (how == 0)
                    c.close();
                  else
                    card.sleepAndWake(60000);
                  wait(20000);
                  backAtStock("at the end");
                });
          add("one kind, a change that fails: " + what, [=] {
            start();
            Client c;
            card.fault = failing(escape, f, times);
            Reply r = sayTo(c, k.word);
            wait(10000);
            agrees("after the answer");
            if (r != Reply::Ok) backAtStock("not taken");
            c.release();
            wait(10000);
            backAtStock("at the end");
          });
        }
      }
}

// The driver starts its power management again while something is held.
void restarts() {
  // A sleep that begins while that start still runs: only its wake opens the
  // way for calls. The long one leaves time for the way back to run into it.
  for (uint64_t at : {1, 10, 19})
    for (uint64_t asleep : {500, 60000})
      add("the driver starts again, and a sleep begins " + std::to_string(at) +
              " ms into it, " + std::to_string(asleep) + " ms long",
          [=] {
            start();
            Client c;
            holdBoth(c);
            auto* t =
                sim::spawn("init", [] { card.restartDriver(true, false); });
            sim::sleepMs(at);
            card.sleepAndWake(asleep);
            sim::join(t);
            wait(40000);
            backAtStock("after the wake");
          });
  // And the other way round: the start comes in the middle of a sleep.
  for (uint64_t at : {10, 30000, 60040})
    add("the driver starts again " + std::to_string(at) + " ms into a sleep",
        [=] {
          start();
          Client c;
          holdBoth(c);
          auto* t = sim::spawn("init", [=] {
            sim::sleepMs(at);
            reinterpret_cast<uint64_t (*)(void*, void*)>(
                sim::entryPoint(kPPInitSymbol))(card.object, nullptr);
          });
          card.sleepAndWake(60000);
          sim::join(t);
          wait(20000);
          backAtStock("after the wake");
          check(!c.status().flag(kFlagOff), "writing stays open");
        });
  for (char word : std::string("PRU")) {
    std::string held = word == 'U'   ? "the undervolt"
                       : word == 'P' ? "230 W"
                                     : "260 W";
    add("the driver starts again: " + held + " goes back, and is taken again",
        [=] {
          start();
          Client c;
          check(sayTo(c, word) == Reply::Ok, "taken");
          wait(kGap);
          size_t from = card.calls.size();
          card.restartDriver(true);
          check(card.calls.size() == from, "nothing is sent before the margin");
          wait(4000);
          check(card.calls.size() != from, "the way back is sent");
          backAtStock("after the start");
          check(c.alive() == Reply::NotOwner, "the program has to ask again");
          wait(kGap);
          check(sayTo(c, word) == Reply::Ok, "taken again");
        });
    add("the driver starts again: a new object that never comes up, " + held,
        [=] {
          start();
          Client c;
          check(sayTo(c, word) == Reply::Ok, "taken");
          wait(kGap);
          size_t from = card.calls.size();
          card.restartDriver(false, false);
          wait(60000);
          Status s = c.status();
          check(card.calls.size() == from, "nothing is sent to it");
          check(s.off() == WriteOff::SecondObject && s.flag(kFlagChanged),
                "writing is off, and what was held is not known to be back");
        });
  }
}

void watchdog() {
  struct Case {
    const char* name;
    std::string words;
    WriteOff off;
  };
  const Case cases[] = {
      {"the undervolt", "U", WriteOff::Od8Watchdog},
      {"260 W", "R", WriteOff::PowerWatchdog},
      {"230 W and the undervolt", "UP", WriteOff::Od8Watchdog},
      {"260 W and the undervolt", "UR", WriteOff::Od8Watchdog},
      {"260 W and a lower voltage", "VR", WriteOff::PowerWatchdog},
  };
  for (const Case& k : cases)
    for (bool blind : {false, true})
      for (bool sleeps : {false, true})
        for (bool fails : {false, true})
          add(std::string("watchdog, ") + (blind ? "no readings" : "95 C") +
                  (sleeps ? ", then a sleep" : "") +
                  (fails ? ", and a call fails: " : ": ") + k.name,
              [=] {
                start();
                Client c;
                Rules rules;
                for (char word : k.words) {
                  check(sayTo(c, word) == Reply::Ok, "taken");
                  rules.say(word);
                  wait(kGap, &c);
                }
                wait(20000, &c);
                check(rules.hold(c), "held");
                if (fails)
                  card.fault = failing(
                      k.words == "U" ? kEscapeOd8Set : kEscapeIsGPUAccessible,
                      Fault::NoData, 1);
                if (blind)
                  card.readings = false;
                else
                  card.hotC = 95;
                if (sleeps) {
                  sim::sleepMs(1);
                  card.sleepAndWake(60000);
                  card.hotC = 50;
                }
                wait(14000);
                backAtStock("at the end");
                if (!sleeps) {
                  Status s = c.status();
                  check(s.flag(kFlagOff) && s.off() == k.off,
                        "writing is off, for the right reason: " +
                            std::string(writeOffText(s.off())));
                }
              });
  add("watchdog: a lower limit and a lower voltage are not watched", [] {
    start();
    Client c;
    c.od8(onlyVolt());
    wait(kGap);
    c.set(230);
    card.hotC = 100;
    card.readings = false;
    wait(60000, &c);
    check(holdsBoth(c, 230), "both are still held");
  });
}

void twoPrograms() {
  add("two programs: the second one gets busy for either kind", [] {
    start();
    Client a, b;
    holdBoth(a);
    check(b.set(230) == Reply::Busy && b.od8(onlyVolt()) == Reply::Busy &&
              b.od8(Od8Want{}) == Reply::Busy,
          "busy");
    check(b.set(240) == Reply::Ok && b.release() == Reply::Ok,
          "giving back what it does not hold changes nothing");
    b.close();
    wait(3000);
    check(holdsBoth(a, 230), "the first one keeps both");
  });
  for (uint64_t seed = 1; seed <= 150; seed++)
    add("two programs at the same time, seed " + std::to_string(seed), [=] {
      start();
      sim::shuffle(seed);
      Client a, b;
      auto body = [](Client* c, int n) {
        for (int i = 0; i < 12; i++) {
          sayTo(*c, "PUVRpuxPU"[(i * n + n) % 9]);
          sim::sleepMs(static_cast<uint64_t>(300 * n));
        }
      };
      auto* one = sim::spawn("one", [&] { body(&a, 5); });
      auto* two = sim::spawn("two", [&] { body(&b, 7); });
      sim::join(one);
      sim::join(two);
      check(!(a.status().flag(kFlagMine) && b.status().flag(kFlagMine)),
            "never two owners");
      agrees("both done");
      a.close();
      b.close();
      wait(6000);
      backAtStock("both closed");
      check(!a.status().flag(kFlagOff), "writing is still open");
    });
}

// Anything, in any order, with fixed seeds: three programs, sleeps, calls that
// fail now and then. Whenever it is quiet, the kext and the card agree.
void randomised() {
  for (uint64_t seed = 1; seed <= 1200; seed++)
    add("random run, seed " + std::to_string(seed), [=] {
      if (seed > 400 && seed <= 1000) card.model = &kOtherCard;
      const bool driver = seed > 800;
      start();
      sim::shuffle(seed);
      uint64_t x = seed * 0x9e3779b97f4a7c15ULL;
      auto dice = [&x](uint64_t n) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        return x % n;
      };
      card.uploadDropsLimit = dice(2) != 0;
      card.od8LostInSleep = dice(2) != 0;
      card.announced = seed % 3 == 0;
      uint64_t bad = seed % 4 == 0 ? 0 : 25 * (seed % 4);
      // Never more than 3 in 4 s: a way back has at least 4 tries.
      std::vector<uint64_t> last(3, 0);
      card.fault = [&dice, &last, bad](const Card::Call& c) {
        if (bad == 0 || dice(bad) != 0) return Fault::None;
        if (last[0] != 0 && c.atMs - last[0] < 4000) return Fault::None;
        last.erase(last.begin());
        last.push_back(c.atMs);
        bool write = c.escape == kEscapeSetPackagePowerLimit ||
                     c.escape == kEscapeOd8Set;
        // Mostly the ones after which writing stays open.
        const Fault some[] = {Fault::Busy,    Fault::NoData,  Fault::Hang,
                              Fault::Refused, Fault::Ignored, Fault::Wrong};
        return some[write && dice(8) == 0 ? dice(6) : 0];
      };
      std::vector<Client*> c = {new Client, new Client, new Client};
      std::vector<sim::Thread*> talking;
      for (int i = 0; i < 150; i++) {
        size_t who = dice(c.size());
        uint64_t what = dice(20);
        if (what < 12) {
          char word = "PPPUUUVRpuxR"[what];
          Client* p = c[who];
          talking.push_back(
              sim::spawn("program", [p, word] { sayTo(*p, word); }));
        } else if (what == 12) {
          c[who]->close();
          c[who] = new Client;
        } else if (what == 13) {
          card.sleepAndWake(dice(100000));
        } else if (what == 14) {
          auto* s =
              sim::spawn("sleep", [&dice] { card.sleepAndWake(dice(20000)); });
          sim::join(s);
        } else if (what == 15) {
          wait(dice(40000));
        } else {
          for (Client* p : c) p->alive();
        }
        if (driver && dice(4) == 0)
          card.driverSends(dice(3) == 0   ? card.model->highW
                           : dice(3) == 0 ? 120 + dice(110)
                                          : card.tableW);
        sim::sleepMs(dice(3) == 0 ? dice(4000) : dice(30));
        if (dice(4) == 0) {
          for (auto* t : talking) sim::join(t);
          talking.clear();
          sim::sleepMs(9000);
          agrees("step " + std::to_string(i));
          if (gFailed) return;
        }
      }
      for (auto* t : talking) sim::join(t);
      card.fault = nullptr;
      for (Client* p : c) p->close();
      wait(20000);
      backAtStock("at the end");
    });
}

// A program that asks for one kind at a time, as every one before 0.10.0 does,
// gets the same answers, texts, numbers and calls to the card as from 0.9.6.
// The sum below is the one 0.9.6's kern_control.cpp gives (`holdtest sum`).
constexpr uint64_t kSum096 = 0x8d3db0f50d94977e;
uint64_t gSum = 0xcbf29ce484222325ULL;
void sum(const std::string& s) {
  for (char ch : s) gSum = (gSum ^ static_cast<uint8_t>(ch)) * 0x100000001b3ULL;
  if (sim::verbose) printf("      | %s\n", s.c_str());
}
void sumState(const Client& c) {
  Status s = c.status();
  std::string line;
  for (uint32_t i = 0; i < kStatusCount; i++)
    line += std::to_string(i == kStFlags ? s.v[i] & 4095 : s.v[i]) + " ";
  sum(line + GPUControl::writeText() + " / " + GPUControl::od8WriteText());
  GPUControl::Od8WriteState o;
  GPUControl::od8WriteState(&o);
  sum(std::to_string(o.held) + " " + std::to_string(o.dirty) + " " +
      std::to_string(o.want.voltMV) + " " + std::to_string(o.want.gfxMaxMHz) +
      " " + std::to_string(GPUControl::holdsAny()));
}
void olderPrograms() {
  start();
  uint64_t x = 20261223;
  auto dice = [&x](uint64_t n) {
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return x % n;
  };
  Client* c = new Client;
  Client* other = new Client;
  char kind = 0;  // what it asked for last: 'P', 'U' or 0
  for (int i = 0; i < 3000; i++) {
    uint64_t what = dice(16);
    if (what < 9) {
      char word = "PRUVPRUVx"[what];
      char k = word == 'P' || word == 'R' ? 'P' : word == 'x' ? 0 : 'U';
      if (k != 0 && kind != 0 && k != kind) {
        // The other kind is given back first, as the app does.
        sum(replyText(static_cast<uint64_t>(c->release())));
        sumState(*c);
        wait(dice(2) == 0 ? 3000 : 1);
      }
      kind = k;
      sum(replyText(static_cast<uint64_t>(sayTo(*c, word))));
    } else if (what == 9 && kind != 0) {
      sum(replyText(static_cast<uint64_t>(sayTo(*c, kind == 'P' ? 'p' : 'u'))));
      kind = 0;
    } else if (what == 10) {
      sum(replyText(static_cast<uint64_t>(sayTo(*other, "PUpux"[dice(5)]))));
      other->release();
    } else if (what == 11) {
      c->close();
      c = new Client;
      kind = 0;
    } else if (what == 12) {
      card.sleepAndWake(dice(30000));
    } else if (what == 13) {
      wait(35000);
    } else {
      sum(replyText(static_cast<uint64_t>(c->alive())));
    }
    sumState(*c);
    wait(dice(3) == 0 ? dice(8000) : dice(40), c);
    sumState(*c);
  }
  c->close();
  wait(10000);
  sumState(*c);
  for (const Card::Call& k : card.calls)
    sum(std::to_string(k.atMs) + " " + std::to_string(k.escape) + " " +
        std::to_string(k.watts) + " " + std::to_string(k.stock));
  check(!c->status().flag(kFlagOff), "writing is still open");
}
void compatible() {
  for (bool announced : {false, true})
    add(std::string("one kind at a time: the same answers, texts and calls as "
                    "0.9.6") +
            (announced ? ", its sleeps announced" : ""),
        [=] {
          card.announced = announced;
          card.announcedMs = 0;
          olderPrograms();
          char text[80];
          snprintf(text, sizeof(text), "the sum is 0x%llx, 0.9.6 gives 0x%llx",
                   gSum, kSum096);
          check(gSum == kSum096, text);
        });
}

// What it costs: the worker sleeps until it is signalled when nothing is
// held, and until the program's 30 s are over when something is.
// Power off and restart with something still held or on its way back.
void powerOff() {
  static const UInt32 kMessages[] = {kIOMessageSystemWillPowerOff,
                                     kIOMessageSystemWillRestart};
  for (UInt32 message : kMessages)
    for (const char* words : {"P", "R", "UV", "UPV", "URV"})
      for (bool closed : {false, true})
        for (uint32_t busy : {0u, 1u, kAlways})
          add(std::string("power off, ") +
                  (message == kMessages[0] ? "" : "restart, ") +
                  (closed ? "the program just died, " : "still held, ") +
                  (busy == 0   ? "the card answers: "
                   : busy == 1 ? "busy once: "
                               : "busy for good: ") +
                  words,
              [=] {
                start();
                Client c;
                for (const char* w = words; *w != 0; w++) {
                  check(sayTo(c, *w) == Reply::Ok, "taken");
                  wait(kGap, &c);
                }
                check(!card.stock(), "something is held");
                if (busy != 0)
                  card.fault =
                      failing(kEscapeIsGPUAccessible, Fault::Busy, busy);
                if (closed) c.close();
                uint64_t before = ms();
                sim::systemMessage(message);
                uint64_t took = ms() - before;
                if (busy != kAlways)
                  check(card.stock(), "the card is at stock");
                check(took <= kPowerOffWaitMs + 20, "it waits 1 s at most");
                size_t calls = card.calls.size();
                sim::sleepMs(20);
                card.stopping = true;
                wait(20000);
                check(card.calls.size() <= calls + 1, "nothing more is sent");
              });
  add("power off, nothing held: no wait", [] {
    start();
    Client c;
    wait(kGap, &c);
    size_t calls = card.calls.size();
    uint64_t before = ms();
    sim::systemMessage(kIOMessageSystemWillPowerOff);
    check(ms() == before && card.calls.size() == calls, "no time and no call");
  });
}

void atRest() {
  add("at rest: the kext's thread never wakes", [] {
    start();
    wait(60000);
    uint64_t before = sim::wakeups("worker");
    wait(24ULL * 3600 * 1000);
    check(sim::wakeups("worker") == before, "woke while nothing was held");
  });
  add("both held: no more wakes than with one", [] {
    start();
    Client c;
    check(c.od8(onlyVolt()) == Reply::Ok, "the voltage");
    wait(60000, &c);
    uint64_t a = sim::wakeups("worker");
    wait(3600000, &c);
    uint64_t one = sim::wakeups("worker") - a;
    check(c.set(230) == Reply::Ok, "the limit");
    wait(60000, &c);
    a = sim::wakeups("worker");
    wait(3600000, &c);
    uint64_t two = sim::wakeups("worker") - a;
    check(one == two && holdsBoth(c, 230),
          std::to_string(one) + " an hour with one, " + std::to_string(two) +
              " with both");
  });
}

}  // namespace

int main(int argc, char** argv) {
  if (argc == 2 && strcmp(argv[1], "sum") == 0) {
    newMac();
    olderPrograms();
    printf("0x%llx\n%s", gSum, gOutput.c_str());
    return gFailed ? 1 : 0;
  }
  std::string only = argc == 3 && strcmp(argv[1], "-v") == 0 ? argv[2] : "";
  sim::verbose = !only.empty();
  both();
  orders();
  order();
  neverAbove();
  driversLimit();
  for (const char* words : {"P", "R", "UV"}) anyMoment("one kind", words);
  for (const char* words : {"UPV", "URV"}) anyMoment("both", words);
  alone();
  restarts();
  faults();
  watchdog();
  twoPrograms();
  randomised();
  compatible();
  powerOff();
  atRest();
  std::vector<size_t> which;
  for (size_t i = 0; i < gChecks.size(); i++)
    if (gChecks[i].name.find(only) != std::string::npos) which.push_back(i);
  auto results = runAll(which);
  // One line per group (the name up to its ':' or ','), and every failure of
  // it, the first three with their log.
  std::map<std::string, std::pair<int, int>> groups;
  std::vector<std::string> names;
  int failures = 0;
  for (size_t i : which) {
    const std::string& name = gChecks[i].name;
    std::string group = name.substr(0, name.find(':'));
    group = group.substr(0, group.find(", seed"));
    group = group.substr(0, group.find(", after step"));
    if (groups.find(group) == groups.end()) names.push_back(group);
    auto& g = groups[group];
    g.first++;
    if (sim::verbose) printf("%s\n%s", name.c_str(), results[i].output.c_str());
    if (results[i].ok) continue;
    g.second++;
    failures++;
    if (g.second <= 3 && !sim::verbose)
      printf("FAIL %s\n%s", name.c_str(), results[i].output.c_str());
  }
  for (auto& n : names)
    printf("%s %s: %d of %d\n", groups[n].second == 0 ? "ok  " : "FAIL",
           n.c_str(), groups[n].first - groups[n].second, groups[n].first);
  printf("%zu checks, %d failed\n", which.size(), failures);
  return failures == 0 ? 0 : 1;
}
