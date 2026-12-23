// holdtest - runs kext/kern_control.cpp itself, unchanged, against a model of
// the card and its driver (cardmodel.hpp) on a small simulated kernel
// (simkernel.hpp). It asks what controltest cannot: that whatever goes wrong,
// and whenever, the card ends up back at stock.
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
    return say("set", w, GPUControl::set(id, w, 0, &closed));
  }
  Reply raise(uint32_t w) {
    return say("raise", w, GPUControl::set(id, w, kSetWantRaise, &closed));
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
  if (!s.flag(kFlagChanged))
    check(card.stock(), when + ": the kext says stock, the card is not" + now);
  if (s.flag(kFlagOff)) return;
  check(s.heldW() == card.limitW, when + ": the limit is another one" + now);
  check((s.od8() == 0) == card.od8Stock(),
        when + ": OD8 is not as the kext says" + now);
  check((s.heldW() != card.tableW || s.od8() != 0) == s.flag(kFlagOwned),
        when + ": something is held and nobody holds it" + now);
}
void backAtStock(const std::string& when) {
  Client looker;
  Status s = looker.status();
  check(card.stock(), when + ": the card is not back at stock");
  check(!s.flag(kFlagChanged) && s.heldW() == card.tableW && s.od8() == 0,
        when + ": the kext does not say stock");
}
void noRuleBroken() {
  for (auto& b : card.broken) check(false, b);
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

// What a program can say, one letter each: a lower limit (P), a raised one
// (R), two OD8 states (U, V), the start-up limit (p), the stock OD8 state (u)
// and release (x). Rules is what must be held after them.
struct Rules {
  uint32_t watts{0};  // 0 = the start-up limit
  int32_t volt{0};    // the OD8 state's voltage, 0 = stock
  void say(char word) {
    switch (word) {
      case 'P':
        watts = 230;
        break;
      case 'R':
        watts = 260;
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
    return card.limitW == (watts != 0 ? watts : 240) &&
           card.cur[kOd8GfxVolt] == (volt != 0 ? volt : 1075) &&
           st.heldW() == card.limitW && (st.od8() != 0) == (volt != 0);
  }
};
Reply sayTo(Client& c, char word) {
  switch (word) {
    case 'P':
      return c.set(230);
    case 'R':
      return c.raise(260);
    case 'U':
      return c.od8(undervolt());
    case 'V':
      return c.od8(onlyVolt());
    case 'p':
      return c.set(240);
    case 'u':
      return c.od8(Od8Want{});
    default:
      return c.release();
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
      {"the driver starts again", [](Client&) { card.restartDriver(true); },
       Then::Open},
      {"the driver starts again with a new object",
       [](Client&) { card.restartDriver(false); }, Then::Off},
      {"the Mac powers off",
       [](Client&) {
         sim::systemMessage(kIOMessageSystemWillPowerOff);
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
// The next 1, 2 or 3 calls fail, on a way back or while a change is asked.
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

void twoPrograms() {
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

// A program that holds one kind at a time gets the same answers, texts, numbers
// and calls to the card as from 0.9.6.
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
  add("one kind at a time: the same answers, texts and calls as 0.9.6", [] {
    olderPrograms();
    char text[80];
    snprintf(text, sizeof(text), "the sum is 0x%llx, 0.9.6 gives 0x%llx", gSum,
             kSum096);
    check(gSum == kSum096, text);
  });
}

// What it costs: the worker sleeps until it is signalled when nothing is
// held, and until the program's 30 s are over when something is.
void atRest() {
  add("at rest: the kext's thread never wakes", [] {
    start();
    wait(60000);
    uint64_t before = sim::wakeups("worker");
    wait(24ULL * 3600 * 1000);
    check(sim::wakeups("worker") == before, "woke while nothing was held");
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
  for (const char* words : {"P", "R", "UV"}) anyMoment("one kind", words);
  alone();
  restarts();
  twoPrograms();
  compatible();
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
