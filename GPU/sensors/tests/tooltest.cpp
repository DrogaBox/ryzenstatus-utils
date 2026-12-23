// Runs gpucontrol's `hold` itself against a pretend kext, a pretend clock and a
// pretend command: every IOKit and process call it makes is replaced below, so
// nothing reaches a real kext. Exit status 0 = every check passed.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <string>
#include <vector>

#include "control_logic.hpp"

namespace fake {
using namespace gpuctl;

struct Kext {
  bool both = true;  // 0.10.0: holds a limit and an OD8 state together
  uint32_t watts = 0;
  bool od8 = false;
  uint64_t lastWrite = 0;
  uint64_t sleepAt = 0, sleepFor = 7000;
  bool slept = false;
  int refuseOd8 = 0;  // refuses the OD8 request number n (1 = the first)
  int od8Asked = 0;
};
struct Command {
  uint64_t endsAt = 0, runs = 20000;
  bool started = false, termed = false;
};
Kext kext;
Command command;
uint64_t now = 0;
uint64_t signalAt = 0;
std::string trace;
void (*handler)(int) = nullptr;

void tick() {
  if (kext.sleepAt != 0 && now >= kext.sleepAt && !kext.slept) {
    kext.slept = true;
    kext.watts = 0;
    kext.od8 = false;
  }
  if (signalAt != 0 && now >= signalAt) {
    signalAt = 0;
    handler(SIGINT);
  }
}
void note(const std::string& what) {
  if (!trace.empty()) trace += ", ";
  trace += what;
}
bool sleeping() {
  return kext.sleepAt != 0 && now >= kext.sleepAt &&
         now < kext.sleepAt + kext.sleepFor;
}
Reply change(bool od8, uint32_t watts) {
  if (sleeping()) return Reply::Sleeping;
  if (!kext.both && (od8 ? kext.watts != 0 : kext.od8)) return Reply::Busy;
  if (kext.lastWrite != 0 && now - kext.lastWrite < kMinChangeGapMs)
    return Reply::TooSoon;
  if (od8 && ++kext.od8Asked == kext.refuseOd8) return Reply::Od8Refused;
  if (od8)
    kext.od8 = true;
  else
    kext.watts = watts;
  kext.lastWrite = now;
  return Reply::Ok;
}
kern_return_t call(io_connect_t, uint32_t selector, const uint64_t* in,
                   uint32_t inCount, uint64_t* out, uint32_t* outCount) {
  tick();
  Reply r = Reply::Ok;
  switch (selector) {
    case kSelStatus:
      memset(out, 0, kStatusCount * sizeof(*out));
      out[kStVersion] = kChannelVersion;
      out[kStFlags] = kFlagReady | kFlagArmed | kFlagOd8Ready |
                      (kext.both ? kFlagBoth : 0) |
                      (kext.watts != 0 || kext.od8 ? kFlagChanged : 0);
      out[kStBootW] = 240;
      out[kStHeldW] = kext.watts != 0 ? kext.watts : 240;
      return KERN_SUCCESS;
    case kSelSet:
      r = change(false, static_cast<uint32_t>(in[1]));
      note((inCount == kSetWireCountRaise ? "raise " : "set ") +
           std::to_string(in[1]) + (r == Reply::Ok ? "" : " no"));
      break;
    case kSelSetOd8:
      r = change(true, 0);
      note(std::string("od8") + (r == Reply::Ok ? "" : " no"));
      out[1] = 0;
      *outCount = 2;
      break;
    case kSelAlive:
      if (kext.watts == 0 && !kext.od8) r = Reply::NotOwner;
      break;
    case kSelRelease:
      kext.watts = 0;
      kext.od8 = false;
      note("release");
      break;
  }
  out[0] = static_cast<uint64_t>(r);
  return KERN_SUCCESS;
}
int spawn(pid_t* pid, const char* name) {
  if (strcmp(name, "missing") == 0) return ENOENT;
  note("start");
  *pid = 77;
  command.started = true;
  command.endsAt = now + command.runs;
  return 0;
}
pid_t wait(int* status) {
  tick();
  if (now < command.endsAt) return 0;
  *status = 7 << 8;
  return 77;
}
int sleepFor(const timespec* t) {
  now += static_cast<uint64_t>(t->tv_sec) * 1000 +
         static_cast<uint64_t>(t->tv_nsec) / 1000000;
  tick();
  return 0;
}
int clock(timespec* t) {
  t->tv_sec = static_cast<time_t>(now / 1000);
  t->tv_nsec = static_cast<long>(now % 1000) * 1000000L;
  return 0;
}
int action(const struct sigaction* a) {
  handler = a->sa_handler;
  return 0;
}
}  // namespace fake

#define IOServiceGetMatchingService(...) (static_cast<io_service_t>(1))
#define IOServiceOpen(s, t, k, c) (*(c) = 1, KERN_SUCCESS)
#define IOServiceClose(...) KERN_SUCCESS
#define IOObjectRelease(...) KERN_SUCCESS
#define IOConnectCallScalarMethod fake::call
#define IORegistryEntryCreateCFProperties(s, ...) ((void)(s), KERN_FAILURE)
#define posix_spawnp(pid, name, ...) fake::spawn(pid, name)
#define waitpid(pid, status, flags) fake::wait(status)
#define kill(pid, sig) (fake::command.termed = true, 0)
#define nanosleep(t, r) fake::sleepFor(t)
#define clock_gettime(c, t) fake::clock(t)
#define sigaction(sig, a, old) fake::action(a)
#define main toolMain
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wunused-variable"
#include "../tool/gpucontrol.cpp"
#pragma clang diagnostic pop
#undef main
#undef sigaction

static int failures = 0;
// Runs the tool with these words; the trace is what it asked of the kext.
static void run(const char* what, std::vector<const char*> words, int rc,
                const std::string& expected) {
  words.insert(words.begin(), "gpucontrol");
  int argc = static_cast<int>(words.size());
  words.push_back(nullptr);
  gSignal = 0;
  gGotTerm = 0;
  int got = toolMain(argc, const_cast<char**>(words.data()));
  bool left = fake::kext.watts != 0 || fake::kext.od8;
  bool ok = got == rc && fake::trace == expected && !left;
  printf("%s %s\n", ok ? "ok  " : "FAIL", what);
  if (!ok) {
    failures++;
    printf("     asked: %s; exit %d%s\n     wanted: %s; exit %d\n",
           fake::trace.c_str(), got, left ? "; something is left" : "",
           expected.c_str(), rc);
  }
  fake::kext = {};
  fake::command = {};
  fake::now += 100000;
  fake::signalAt = 0;
  fake::trace.clear();
}

int main() {
  using fake::kext;
  fake::now = 1000;
  run("a limit alone", {"hold", "power", "230", "--", "game"}, 7,
      "set 230, start, release");
  run("a raised limit alone", {"hold", "power", "260", "raise", "--", "game"},
      7, "raise 260, start, release");
  run("an undervolt alone", {"hold", "volt", "1050", "--", "game"}, 7,
      "od8, start, release");
  run("both: the lower limit first, the second one 2 s later",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 7,
      "set 230, od8, start, release");
  run("both: the raised limit last",
      {"hold", "power", "260", "raise", "volt", "1050", "gfxmax", "2300", "--",
       "game"},
      7, "od8, raise 260, start, release");
  kext.both = false;
  run("both, on an older kext: said so, nothing asked",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 1, "");
  kext.both = false;
  run("one alone on an older kext, as before",
      {"hold", "power", "230", "--", "game"}, 7, "set 230, start, release");
  kext.refuseOd8 = 1;
  run("the second one refused: the first goes back, no command",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 1,
      "set 230, od8 no, release");
  fake::command.runs = 40000;
  kext.sleepAt = fake::now + 9000;
  run("both again after a sleep, 2 s apart",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 7,
      "set 230, od8, start, set 230 no, set 230, od8, release");
  fake::command.runs = 40000;
  kext.sleepAt = fake::now + 9000;
  kext.refuseOd8 = 2;
  run("the second one refused after a sleep: nothing stays held",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 7,
      "set 230, od8, start, set 230 no, set 230, od8 no, release, "
      "release");
  fake::signalAt = fake::now + 1000;
  run("Ctrl-C between the two: the first goes back, no command",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 130,
      "set 230, release");
  fake::signalAt = fake::now + 8000;
  run("Ctrl-C while the command runs: both go back at once",
      {"hold", "power", "230", "volt", "1050", "--", "game"}, 7,
      "set 230, od8, start, release");
  run("a command that is not there: both go back",
      {"hold", "power", "230", "volt", "1050", "--", "missing"}, 127,
      "set 230, od8, release");
  run("the start-up limit: nothing to hold",
      {"hold", "power", "240", "volt", "1050", "--", "game"}, 1, "");
  run("no command", {"hold", "power", "230", "volt", "1050", "--"}, 64, "");
  run("no --", {"hold", "power", "230", "volt", "1050"}, 64, "");
  run("a word it does not know",
      {"hold", "power", "230", "memory", "2000", "--", "game"}, 64, "");
  run("nothing to hold", {"hold", "--", "a", "b", "c"}, 64, "");
  run("not a number", {"hold", "power", "x", "--", "game"}, 64, "");
  if (failures != 0) printf("%d FAILED\n", failures);
  return failures == 0 ? 0 : 1;
}
