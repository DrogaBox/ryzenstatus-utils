//
//  simkernel.cpp - see simkernel.hpp.
//
#include "simkernel.hpp"

#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

#include <deque>

namespace sim {

struct Thread {
  enum class Wait { Run, Sleep, Event, Lock, Sem, Join, Done };
  std::string name;
  pthread_t pt{};
  pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
  std::function<void()> body;
  Wait wait{Wait::Run};
  const void* on{nullptr};
  uint64_t deadline{0};  // 0 = none
  bool timedOut{false};
  bool ended{false};  // by restart(): it stops where it waits
  uint64_t wakeups{0};
};
struct Semaphore {
  int count{0};
};

namespace {
// Held by the one thread that runs; every wait gives it to the next one.
pthread_mutex_t gBaton = PTHREAD_MUTEX_INITIALIZER;
std::vector<Thread*> gThreads;
Thread* gCurrent = nullptr;
Thread* gFirst = nullptr;  // runNow
constexpr uint64_t kStart = 1000ULL * 1000 * 1000 * 1000;
uint64_t gNow = kStart;
uint64_t gRandom = 0;
std::deque<std::string> gTail;

uint64_t nextRandom() {
  // splitmix64
  uint64_t z = (gRandom += 0x9e3779b97f4a7c15ULL);
  z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
  z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
  return z ^ (z >> 31);
}

Thread* mainThread() {
  static Thread* t = [] {
    auto* m = new Thread;
    m->name = "test";
    m->pt = pthread_self();
    pthread_mutex_lock(&gBaton);
    gThreads.push_back(m);
    gCurrent = m;
    return m;
  }();
  return t;
}

// The next thread to run. When every one waits, the clock goes to the first
// deadline.
Thread* pick() {
  for (;;) {
    if (gFirst != nullptr && gFirst->wait == Thread::Wait::Run) return gFirst;
    std::vector<Thread*> ready;
    for (Thread* t : gThreads)
      if (t->wait == Thread::Wait::Run) ready.push_back(t);
    if (!ready.empty()) {
      if (gRandom != 0) return ready[nextRandom() % ready.size()];
      for (Thread* t : ready)
        if (t == gCurrent) return t;
      return ready[0];
    }
    Thread* first = nullptr;
    for (Thread* t : gThreads)
      if (t->deadline != 0 && t->wait != Thread::Wait::Done &&
          (first == nullptr || t->deadline < first->deadline))
        first = t;
    if (first == nullptr) die("every thread waits for good");
    if (first->deadline > gNow) gNow = first->deadline;
    first->timedOut = true;
    first->wait = Thread::Wait::Run;
  }
}
void waitForTurn(Thread* me) {
  while (gCurrent != me) pthread_cond_wait(&me->cv, &gBaton);
  if (!me->ended) return;
  me->wait = Thread::Wait::Done;
  gCurrent = gThreads[0];
  pthread_cond_signal(&gCurrent->cv);
  pthread_mutex_unlock(&gBaton);
  pthread_exit(nullptr);
}
void switchTo(Thread* next) {
  Thread* me = gCurrent;
  if (next == me) return;
  gCurrent = next;
  pthread_cond_signal(&next->cv);
  waitForTurn(me);
}
// The calling thread waits; true when its deadline ended the wait.
bool block(Thread::Wait why, const void* on, uint64_t deadline) {
  Thread* me = gCurrent;
  me->wait = why;
  me->on = on;
  me->deadline = deadline;
  me->timedOut = false;
  if (gFirst == me) gFirst = nullptr;
  switchTo(pick());
  me->deadline = 0;
  me->on = nullptr;
  me->wakeups++;
  return me->timedOut;
}
void wake(Thread::Wait why, const void* on, bool one) {
  for (Thread* t : gThreads)
    if (t->wait == why && t->on == on) {
      t->wait = Thread::Wait::Run;
      if (one) return;
    }
}
[[noreturn]] void finish(Thread* me) {
  me->wait = Thread::Wait::Done;
  me->deadline = 0;
  if (gFirst == me) gFirst = nullptr;
  wake(Thread::Wait::Join, me, false);
  Thread* next = pick();
  gCurrent = next;
  pthread_cond_signal(&next->cv);
  pthread_mutex_unlock(&gBaton);
  pthread_exit(nullptr);
}
void* start(void* p) {
  auto* me = static_cast<Thread*>(p);
  pthread_mutex_lock(&gBaton);
  waitForTurn(me);
  me->body();
  finish(me);
}
}  // namespace

std::function<void(uint64_t, const char*)> onStep;
uint64_t steps = 0;
bool verbose = false;

uint64_t now() { return gNow; }
Thread* current() {
  mainThread();
  return gCurrent;
}
Thread* spawn(const char* name, std::function<void()> body) {
  mainThread();
  auto* t = new Thread;
  t->name = name;
  t->body = std::move(body);
  gThreads.push_back(t);
  if (pthread_create(&t->pt, nullptr, start, t) != 0) die("no thread");
  pthread_detach(t->pt);
  return t;
}
void sleepMs(uint64_t ms) {
  mainThread();
  block(Thread::Wait::Sleep, nullptr, gNow + (ms == 0 ? 1 : ms * 1000000));
}
void join(Thread* t) {
  mainThread();
  while (t->wait != Thread::Wait::Done) block(Thread::Wait::Join, t, 0);
}
void step(const char* what) {
  mainThread();
  steps++;
  if (onStep) onStep(steps, what);
  if (gRandom != 0 || gFirst != nullptr) switchTo(pick());
}
void runNow(Thread* t) { gFirst = t; }
void shuffle(uint64_t seed) { gRandom = seed; }
uint64_t wakeups(const char* threadName) {
  for (Thread* t : gThreads)
    if (t->name == threadName) return t->wakeups;
  return 0;
}
void log(const char* fmt, ...) {
  char line[512];
  int n = snprintf(line, sizeof(line), "%10.3f [%s] ",
                   static_cast<double>(gNow) / 1e9 - 1000,
                   gCurrent ? gCurrent->name.c_str() : "-");
  va_list args;
  va_start(args, fmt);
  vsnprintf(line + n, sizeof(line) - static_cast<size_t>(n), fmt, args);
  va_end(args);
  if (verbose) printf("      %s\n", line);
  gTail.push_back(line);
  if (gTail.size() > 60) gTail.pop_front();
}
std::string tail() {
  std::string all;
  for (auto& l : gTail) all += "      " + l + "\n";
  return all;
}
void die(const char* why) {
  printf("FAIL %s\n%s", why, tail().c_str());
  fflush(stdout);
  _exit(3);
}

// --------------------------------------------------- the driver's library ----
IOService* gpu = nullptr;
std::map<std::string, uint64_t> bootArgs;
std::map<std::string, DriverFunction> driver;

namespace {
constexpr size_t kSlot = 128;
uint8_t* gLibrary = nullptr;
std::map<std::string, void*> gRouted;
IOServiceInterestHandler gSystemHandler = nullptr, gGpuHandler = nullptr;
std::vector<std::pair<void (*)(void*, KernelPatcher&), void*>> gPatcherLoad;

// ppCWDDE is called at its own address, so there must be code there: its
// checked first 24 bytes, then code that undoes them and goes to the model.
//   add rsp, 0x18; pop rbx; pop r12; pop r13; pop r14; pop r15; pop rbp;
//   jmp [rip+0]; <address>
const uint8_t kUndoAndJump[] = {0x48, 0x83, 0xc4, 0x18, 0x5b, 0x41, 0x5c,
                                0x41, 0x5d, 0x41, 0x5e, 0x41, 0x5f, 0x5d,
                                0xff, 0x25, 0x00, 0x00, 0x00, 0x00};

void buildLibrary() {
  if (gLibrary != nullptr) return;
  void* p = mmap(nullptr, librarySize(), PROT_READ | PROT_WRITE | PROT_EXEC,
                 MAP_PRIVATE | MAP_ANON, -1, 0);
  if (p == MAP_FAILED) die("no executable memory for the driver's library");
  gLibrary = static_cast<uint8_t*>(p);
  size_t at = kSlot;
  for (auto& [symbol, f] : driver) {
    memcpy(gLibrary + at, f.entry.data(), f.entry.size());
    if (f.called) {
      uint8_t* q = gLibrary + at + f.entry.size();
      memcpy(q, kUndoAndJump, sizeof(kUndoAndJump));
      memcpy(q + sizeof(kUndoAndJump), &f.function, sizeof(f.function));
    }
    at += kSlot;
  }
}
uint8_t* slot(const char* symbol) {
  buildLibrary();
  size_t at = kSlot;
  for (auto& [name, f] : driver) {
    if (name == symbol) return gLibrary + at;
    at += kSlot;
  }
  return nullptr;
}
}  // namespace

size_t librarySize() { return 64 * kSlot; }
mach_vm_address_t libraryAddress() {
  buildLibrary();
  return reinterpret_cast<mach_vm_address_t>(gLibrary);
}
void* entryPoint(const char* symbol) {
  auto r = gRouted.find(symbol);
  if (r != gRouted.end()) return r->second;
  auto d = driver.find(symbol);
  if (d == driver.end()) die(symbol);
  return d->second.function;
}
void runPatcherCallbacks(KernelPatcher& patcher) {
  for (auto& [f, user] : gPatcherLoad) f(user, patcher);
}
void systemMessage(UInt32 message) {
  if (gSystemHandler)
    gSystemHandler(nullptr, nullptr, message, nullptr, nullptr, 0);
}
void gpuMessage(UInt32 message) {
  if (gGpuHandler) gGpuHandler(nullptr, nullptr, message, gpu, nullptr, 0);
}

namespace {
struct Section {
  uint8_t* at;
  unsigned long size;
  std::vector<uint8_t> asLoaded;
};
// Byte by byte: the sanitizer keeps forbidden gaps between the variables.
__attribute__((no_sanitize("address"))) void copyRaw(volatile uint8_t* to,
                                                     const volatile uint8_t* at,
                                                     size_t n) {
  for (size_t i = 0; i < n; i++) to[i] = at[i];
}
std::vector<Section> sectionsOf(const char* image) {
  std::vector<Section> all;
  for (uint32_t i = 0; i < _dyld_image_count(); i++) {
    if (strstr(_dyld_get_image_name(i), image) == nullptr) continue;
    auto h = reinterpret_cast<const mach_header_64*>(_dyld_get_image_header(i));
    for (const char* name : {"__data", "__bss", "__common"}) {
      Section s{nullptr, 0, {}};
      s.at = getsectiondata(h, "__DATA", name, &s.size);
      if (s.at == nullptr) continue;
      s.asLoaded.resize(s.size);
      copyRaw(s.asLoaded.data(), s.at, s.size);
      all.push_back(std::move(s));
    }
  }
  if (all.empty()) die("the code under test has no variables of its own");
  return all;
}
}  // namespace

void restart(const char* image) {
  static std::vector<Section> sections = sectionsOf(image);
  Thread* me = mainThread();
  for (size_t i = 1; i < gThreads.size(); i++) {
    Thread* t = gThreads[i];
    if (t->wait != Thread::Wait::Done) {
      t->ended = true;
      switchTo(t);
    }
    delete t;
  }
  gThreads = {me};
  for (Section& s : sections) copyRaw(s.at, s.asLoaded.data(), s.size);
  me->wakeups = 0;
  gFirst = nullptr;
  gNow = kStart;
  gRandom = 0;
  gTail.clear();
  onStep = nullptr;
  steps = 0;
  if (gLibrary != nullptr) munmap(gLibrary, librarySize());
  gLibrary = nullptr;
  gRouted.clear();
  gPatcherLoad.clear();
  gSystemHandler = nullptr;
  gGpuHandler = nullptr;
  bootArgs.clear();
  driver.clear();
  gpu = nullptr;
}
}  // namespace sim

using sim::Thread;

// ------------------------------------------------------------- the kernel ----
task_t kernel_task = nullptr;
struct IOLock {
  Thread* owner{nullptr};
};
IOLock* IOLockAlloc() { return new IOLock; }
void IOLockLock(IOLock* l) {
  sim::step("lock");
  Thread* me = sim::current();
  if (l->owner == me) sim::die("a lock taken twice by one thread");
  while (l->owner != nullptr) sim::block(Thread::Wait::Lock, l, 0);
  l->owner = me;
}
void IOLockUnlock(IOLock* l) {
  if (l->owner != sim::current()) sim::die("a lock given back by another one");
  l->owner = nullptr;
  sim::wake(Thread::Wait::Lock, l, false);
  sim::step("unlock");
}
int IOLockSleepDeadline(IOLock* l, void* event, uint64_t deadline, int) {
  if (l->owner != sim::current()) sim::die("a wait without its lock");
  l->owner = nullptr;
  sim::wake(Thread::Wait::Lock, l, false);
  bool late = sim::block(Thread::Wait::Event, event, deadline);
  while (l->owner != nullptr) sim::block(Thread::Wait::Lock, l, 0);
  l->owner = sim::current();
  return late ? THREAD_TIMED_OUT : THREAD_AWAKENED;
}
void IOLockWakeup(IOLock*, void* event, bool one) {
  sim::wake(Thread::Wait::Event, event, one);
}
void* IOMalloc(size_t size) { return malloc(size); }
void IOFree(void* p, size_t) { free(p); }

kern_return_t semaphore_create(task_t, semaphore_t* s, int, int) {
  *s = new sim::Semaphore;
  return KERN_SUCCESS;
}
kern_return_t semaphore_destroy(task_t, semaphore_t s) {
  delete s;
  return KERN_SUCCESS;
}
kern_return_t semaphore_signal(semaphore_t s) {
  s->count++;
  sim::wake(Thread::Wait::Sem, s, true);
  return KERN_SUCCESS;
}
kern_return_t semaphore_wait(semaphore_t s) {
  while (s->count == 0) sim::block(Thread::Wait::Sem, s, 0);
  s->count--;
  return KERN_SUCCESS;
}
kern_return_t semaphore_wait_deadline(semaphore_t s, uint64_t deadline) {
  while (s->count == 0)
    if (sim::block(Thread::Wait::Sem, s, deadline))
      return KERN_OPERATION_TIMED_OUT;
  s->count--;
  return KERN_SUCCESS;
}
uint64_t mach_absolute_time() { return sim::now(); }
void absolutetime_to_nanoseconds(uint64_t abs, uint64_t* ns) { *ns = abs; }
void nanoseconds_to_absolutetime(uint64_t ns, uint64_t* abs) { *abs = ns; }
void clock_interval_to_deadline(uint32_t interval, uint32_t scale,
                                uint64_t* deadline) {
  *deadline = sim::now() + static_cast<uint64_t>(interval) * scale;
}
thread_t current_thread() { return sim::current(); }
kern_return_t kernel_thread_start(void (*f)(void*, wait_result_t), void* param,
                                  thread_t* out) {
  *out = sim::spawn("worker", [f, param] { f(param, 0); });
  return KERN_SUCCESS;
}
void thread_deallocate(thread_t) {}
void thread_terminate(thread_t t) { sim::finish(t); }
bool PE_parse_boot_argn(const char* name, void* out, int size) {
  auto a = sim::bootArgs.find(name);
  if (a == sim::bootArgs.end()) return false;
  memcpy(out, &a->second, static_cast<size_t>(size));
  return true;
}
UInt32 OSBitOrAtomic(UInt32 mask, volatile UInt32* p) {
  return __atomic_fetch_or(p, mask, __ATOMIC_SEQ_CST);
}
SInt64 OSIncrementAtomic64(volatile SInt64* p) {
  return __atomic_fetch_add(p, 1, __ATOMIC_SEQ_CST);
}

// ------------------------------------------------- libkern and IOKit objects
// --
OSNumber* OSNumber::withNumber(unsigned long long v, unsigned bits) {
  auto* n = new OSNumber;
  n->value = bits >= 64 ? v : v & ((1ULL << bits) - 1);
  return n;
}
OSString* OSString::withCString(const char* s) {
  auto* o = new OSString;
  o->text = s;
  return o;
}
bool OSArray::setObject(OSObject* o) {
  o->retain();
  items.push_back(o);
  return true;
}
OSArray::~OSArray() {
  for (OSObject* o : items) o->release();
}
bool OSDictionary::setObject(const char* key, OSObject* o) {
  o->retain();
  auto old = items.find(key);
  if (old != items.end()) old->second->release();
  items[key] = o;
  return true;
}
OSObject* OSDictionary::getObject(const char* key) const {
  auto o = items.find(key);
  return o == items.end() ? nullptr : o->second;
}
OSDictionary::~OSDictionary() {
  for (auto& [key, o] : items) o->release();
}
bool IORegistryEntry::setProperty(const char* key, unsigned long long v,
                                  unsigned bits) {
  auto* n = OSNumber::withNumber(v, bits);
  table.setObject(key, n);
  n->release();
  return true;
}
const char* gIOGeneralInterest = "IOGeneralInterest";
IONotifier* IOService::registerInterest(const char*, IOServiceInterestHandler h,
                                        void*, void*) {
  sim::gGpuHandler = h;
  return new IONotifier;
}
IONotifier* registerPrioritySleepWakeInterest(IOServiceInterestHandler h, void*,
                                              void*) {
  sim::gSystemHandler = h;
  return new IONotifier;
}

// ---------------------------------------------------------------------- Lilu
// --
LiluAPI lilu;
bool checkKernelArgument(const char* name) {
  return sim::bootArgs.count(name) != 0;
}
mach_vm_address_t KernelPatcher::solveSymbol(size_t, const char* symbol,
                                             mach_vm_address_t, size_t) {
  return reinterpret_cast<mach_vm_address_t>(sim::slot(symbol));
}
void KernelPatcher::route(RouteRequest& r) {
  uint8_t* entry = sim::slot(r.symbol);
  entry[0] = 0xff;
  entry[1] = 0x25;
  *r.org =
      reinterpret_cast<mach_vm_address_t>(sim::driver.at(r.symbol).function);
  sim::gRouted[r.symbol] = r.to;
}
LiluAPI::Error LiluAPI::onPatcherLoad(void (*f)(void*, KernelPatcher&),
                                      void* user) {
  sim::gPatcherLoad.push_back({f, user});
  return Error::NoError;
}
DeviceInfo* DeviceInfo::create() {
  auto* d = new DeviceInfo;
  d->videoExternal.push_back(ExternalVideo{sim::gpu});
  return d;
}
bool WIOKit::getOSDataValue(const OSObject* o, const char* name,
                            uint32_t& out) {
  auto entry = dynamic_cast<const IORegistryEntry*>(o);
  auto n = entry ? dynamic_cast<OSNumber*>(entry->getProperty(name)) : nullptr;
  if (n == nullptr) return false;
  out = static_cast<uint32_t>(n->value);
  return true;
}
