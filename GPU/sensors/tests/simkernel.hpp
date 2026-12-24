//
//  simkernel.hpp - just enough of the kernel and of Lilu to run
//  kext/kern_control.cpp, unchanged, inside a test program (holdtest.cpp).
//
//  Every kernel or Lilu header that file includes is replaced, for the tests
//  only, by a one-line header that includes this one (build.sh writes them).
//
//  Threads are real threads but only one runs at a time, and the clock is
//  virtual: it moves only when every thread waits, to the first deadline. So a
//  run is the same every time, hours pass at once, and a test can put an event
//  (a sleep, a client that dies) between any two steps of the kext:
//  sim::step() counts them and calls the test's hook.
//
#ifndef GPUSENSORS_SIMKERNEL_HPP
#define GPUSENSORS_SIMKERNEL_HPP

#include <mach/kern_return.h>
#include <mach/vm_types.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include <functional>
#include <map>
#include <string>
#include <vector>

// ------------------------------------------------------------ the scheduler --
namespace sim {
struct Thread;
struct Semaphore;

uint64_t now();  // virtual nanoseconds
// Starts a thread; it runs when the one that started it waits.
Thread* spawn(const char* name, std::function<void()> body);
// The calling thread waits `ms`; the others run meanwhile.
void sleepMs(uint64_t ms);
void join(Thread* t);
Thread* current();
// One step of the code under test is over (a lock taken or given back, a
// driver call begun or ended). Calls the hook with its number.
void step(const char* what);
extern std::function<void(uint64_t step, const char* what)> onStep;
extern uint64_t steps;
// Runs `t` before anything else, now.
void runNow(Thread* t);
// Which waiting thread goes on is picked at random at every step instead of in
// a fixed order (0 = the fixed order).
void shuffle(uint64_t seed);
// How often the thread of that name came back from a wait, however it ended.
uint64_t wakeups(const char* threadName);
[[noreturn]] void die(const char* why);
void log(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
extern bool verbose;
std::string tail();  // the last log lines, for a failure
}  // namespace sim

// ---------------------------------------------------------------- the kernel
// --
using SInt32 = int32_t;
using UInt32 = uint32_t;
using SInt64 = int64_t;
using UInt64 = uint64_t;
using IOReturn = kern_return_t;
using thread_t = sim::Thread*;
using semaphore_t = sim::Semaphore*;
using task_t = void*;
using wait_result_t = int;
using IOByteCount = uint64_t;

constexpr IOReturn kIOReturnSuccess = 0;
constexpr int THREAD_AWAKENED = 0;
constexpr int THREAD_TIMED_OUT = 1;
constexpr int THREAD_UNINT = 0;
constexpr int THREAD_ABORTSAFE = 2;
constexpr int SYNC_POLICY_FIFO = 0;
constexpr uint32_t kMillisecondScale = 1000 * 1000;
constexpr UInt32 kIOMessageServiceIsTerminated = 0xe0000010;
constexpr UInt32 kIOMessageSystemWillPowerOff = 0xe0000250;
constexpr UInt32 kIOMessageSystemWillRestart = 0xe0000310;
constexpr UInt32 kIOMessageSystemWillSleep = 0xe0000280;
extern task_t kernel_task;

struct IOLock;
IOLock* IOLockAlloc();
void IOLockLock(IOLock* lock);
void IOLockUnlock(IOLock* lock);
int IOLockSleepDeadline(IOLock* lock, void* event, uint64_t deadline,
                        int interruptible);
void IOLockWakeup(IOLock* lock, void* event, bool one);
void* IOMalloc(size_t size);
void IOFree(void* p, size_t size);

#define semaphore_create sim_semaphore_create
#define semaphore_destroy sim_semaphore_destroy
#define semaphore_signal sim_semaphore_signal
#define semaphore_wait sim_semaphore_wait
#define semaphore_wait_deadline sim_semaphore_wait_deadline
#define mach_absolute_time sim_absolute_time
#define current_thread sim_current_thread
#define thread_deallocate sim_thread_deallocate
#define thread_terminate sim_thread_terminate
kern_return_t semaphore_create(task_t, semaphore_t* s, int, int);
kern_return_t semaphore_destroy(task_t, semaphore_t s);
kern_return_t semaphore_signal(semaphore_t s);
kern_return_t semaphore_wait(semaphore_t s);
kern_return_t semaphore_wait_deadline(semaphore_t s, uint64_t deadline);
uint64_t mach_absolute_time();
void absolutetime_to_nanoseconds(uint64_t abs, uint64_t* ns);
void nanoseconds_to_absolutetime(uint64_t ns, uint64_t* abs);
void clock_interval_to_deadline(uint32_t interval, uint32_t scale,
                                uint64_t* deadline);
thread_t current_thread();
kern_return_t kernel_thread_start(void (*f)(void*, wait_result_t), void* param,
                                  thread_t* out);
void thread_deallocate(thread_t);
[[noreturn]] void thread_terminate(thread_t);
bool PE_parse_boot_argn(const char* name, void* out, int size);
UInt32 OSBitOrAtomic(UInt32 mask, volatile UInt32* p);
SInt64 OSIncrementAtomic64(volatile SInt64* p);

// ------------------------------------------------- libkern and IOKit objects
// --
struct OSObject {
  virtual ~OSObject() = default;
  void retain() { refs++; }
  void release() {
    if (--refs == 0) delete this;
  }
  int refs{1};
};
#define OSDynamicCast(type, inst) dynamic_cast<type*>(inst)
struct OSNumber : OSObject {
  static OSNumber* withNumber(unsigned long long v, unsigned bits);
  unsigned long long value{0};
};
struct OSString : OSObject {
  static OSString* withCString(const char* s);
  std::string text;
};
struct OSData : OSObject {
  unsigned getLength() const { return static_cast<unsigned>(bytes.size()); }
  const void* getBytesNoCopy() const { return bytes.data(); }
  std::vector<uint8_t> bytes;
};
struct OSArray : OSObject {
  static OSArray* withCapacity(unsigned) { return new OSArray; }
  bool setObject(OSObject* o);
  ~OSArray() override;
  std::vector<OSObject*> items;
};
class OSDictionary : public OSObject {
 public:
  static OSDictionary* withCapacity(unsigned) { return new OSDictionary; }
  bool setObject(const char* key, OSObject* o);
  OSObject* getObject(const char* key) const;
  ~OSDictionary() override;
  std::map<std::string, OSObject*> items;
};
struct IORegistryEntry : OSObject {
  bool setProperty(const char* key, unsigned long long v, unsigned bits);
  OSObject* getProperty(const char* key) const { return table.getObject(key); }
  OSDictionary table;
};
struct IONotifier : OSObject {
  void remove() {}
};
struct IOService;
using IOServiceInterestHandler = IOReturn (*)(void* target, void* refCon,
                                              UInt32 messageType,
                                              IOService* provider,
                                              void* messageArgument,
                                              vm_size_t argSize);
extern const char* gIOGeneralInterest;
struct IOService : IORegistryEntry {
  IONotifier* registerInterest(const char* type, IOServiceInterestHandler h,
                               void* target, void* ref);
};
IONotifier* registerPrioritySleepWakeInterest(IOServiceInterestHandler h,
                                              void* target, void* ref);

// ---------------------------------------------------------------------- Lilu
// --
#define SYSLOG(module, fmt, ...) \
  sim::log(module ": " fmt __VA_OPT__(, ) __VA_ARGS__)
bool checkKernelArgument(const char* name);

class KernelPatcher {
 public:
  enum class Error { NoError = 0 };
  struct RouteRequest {
    RouteRequest(const char* s, void* t, mach_vm_address_t& o)
        : symbol(s), to(t), org(&o) {}
    const char* symbol;
    void* to;
    mach_vm_address_t* org;
  };
  mach_vm_address_t solveSymbol(size_t index, const char* symbol,
                                mach_vm_address_t address, size_t size);
  template <size_t N>
  bool routeMultipleLong(size_t, RouteRequest (&requests)[N], mach_vm_address_t,
                         size_t) {
    for (auto& r : requests) route(r);
    return true;
  }
  Error getError() { return Error::NoError; }
  void clearError() {}

 private:
  void route(RouteRequest& r);
};
class LiluAPI {
 public:
  enum class Error { NoError = 0 };
  Error onPatcherLoad(void (*f)(void*, KernelPatcher&), void* user);
};
extern LiluAPI lilu;
struct DeviceInfo {
  struct ExternalVideo {
    IORegistryEntry* video;
  };
  static DeviceInfo* create();
  static void deleter(DeviceInfo* d) { delete d; }
  IORegistryEntry* videoBuiltin{nullptr};
  std::vector<ExternalVideo> videoExternal;
};
struct WIOKit {
  static bool getOSDataValue(const OSObject* o, const char* name,
                             uint32_t& out);
};

// ------------------------------------------- what the test program provides --
namespace sim {
extern IOService* gpu;  // the one card in the Mac
extern std::map<std::string, uint64_t> bootArgs;
// The driver's functions by symbol: the first bytes each must start with, and
// the function to run. Set before GPUControl::onLibrary.
struct DriverFunction {
  std::vector<uint8_t> entry;
  void* function;
  // Called straight at its address, never routed: made executable.
  bool called;
};
extern std::map<std::string, DriverFunction> driver;
// The address of the driver's function as its own callers reach it: the
// kext's wrapper once it is routed.
void* entryPoint(const char* symbol);
mach_vm_address_t libraryAddress();
size_t librarySize();
void runPatcherCallbacks(KernelPatcher& patcher);
void systemMessage(UInt32 message);  // to registerPrioritySleepWakeInterest
void gpuMessage(UInt32 message);     // to the card's general interest
// The Mac starts again: every thread but the test's ends, the clock and the
// driver are new, and the variables of the code under test (a library of its
// own, named by `image`) are as when it was loaded.
void restart(const char* image);
}  // namespace sim

#endif  // GPUSENSORS_SIMKERNEL_HPP
