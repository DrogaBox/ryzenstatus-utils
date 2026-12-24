//
//  AMDCCDScheduler.cpp
//  Keeps the threads of one process on one CCD (one L3) on Ryzen CPUs with several CCDs.
//
//  xnu builds one processor set (pset) per last-level cache on x86, so a 2-CCD Ryzen has two psets.
//  Where a thread starts its search for a CPU is decided by choose_starting_pset():
//    - a thread that ran before starts in the pset of its last processor, wherever that was;
//    - a new thread goes to choose_next_pset(task->pset_hint): the NEXT pset, on purpose;
//    - task->pset_hint is rewritten by thread_setrun() after every placement of any thread of the
//      task, so it follows whichever thread was placed last and flips between the CCDs.
//  Threads that talk to each other therefore end up on both CCDs and every cache-line hand-off
//  crosses the Infinity Fabric (~155 ns round trip instead of ~65 ns on a 5900XT).
//
//  This Lilu plugin wraps choose_starting_pset(). Mode 1 (default) gives each process a fixed home
//  pset the first time it is seen (the pset xnu itself chose for the process, which alternates
//  between processes) and starts every placement of its threads there, as an affinity set shared by
//  the whole process would, but only while the home pset has an idle primary (physical) core, the
//  test choose_processor_smt() makes first. When the home CCD has none the kernel's choice stands,
//  so an all-core job still spreads over both CCDs.
//  Realtime threads, threads with an explicit affinity set and kernel_task threads are left alone.
//
//  Two more rules, both off until they are asked for:
//
//  ccd_rank, with the firmware's core ranking (AMDRyzenCPUPowerManagement 3.48.0 publishes it), also
//  chooses the core. xnu keeps a waking thread on its last core while that one is idle, and so does
//  this; any other thread gets the lowest-numbered idle core from xnu, and the best idle one here.
//  And a process with one thread at work, which has nobody to stay close to, borrows the better CCD
//  while nobody works there. It goes home when it rests or when somebody else starts to work there.
//
//  ccd_rest: a home is not for life. When a process wakes up after a second without a placement, none
//  of its threads is running, its CCD is more than half busy and another one is more than half idle,
//  that one becomes its home.
//
//  Mode 2 is the 0.1.0 behaviour (only a thread's first placement, towards task->pset_hint), kept
//  for comparisons. Mode 0 calls the original only.
//
//  The hook is installed only if the function's bytes match one of the layouts it was written
//  against: macOS 14.8.9 (23J631), 15.8.2/15.8.3 (24H232/24H241, one kernel) and 26.7.2 to 26.7.4
//  (25G332/25G342, one kernel, and 25G429). On any other kernel it stays off and says why in sysctl
//  debug.ccd_log.
//
//  Boot-args: -ccdoff (do not load), -ccddbg (Lilu debug log), ccdmode=0|1|2 (start mode, default 1),
//             ccdrank=0|1 (use the core ranking, default 0), ccdrest=<ms> (rest after which a home is
//             chosen again, 100 to 60000; default 0, never).
//  sysctls:   debug.ccd_mode, debug.ccd_rank, debug.ccd_rest (rw, root), debug.ccd_state,
//             debug.ccd_stat, debug.ccd_log (read).
//

#include <Headers/plugin_start.hpp>
#include <Headers/kern_api.hpp>
#include <sys/sysctl.h>

// ---- Layouts (IDA/Hex-Rays of each kernel's _choose_starting_pset and CPU picker) ---------------
// Same in every build: thread->sched_pri (int16), pset->pset_id (uint32 at +0),
// processor->processor_set (the load after last_processor in every kHead) and
// processor->active_thread (kWork).
static constexpr size_t kThreadSchedPri     = 0x434;  // thread->sched_pri (int16)
static constexpr size_t kPsetId             = 0x0;    // pset->pset_id (read as uint32 by the kernel)
static constexpr size_t kProcessorSet       = 0x28;   // processor->processor_set
static constexpr size_t kActiveThread       = 0x10;   // processor->active_thread
static constexpr int16_t kBasePriRtQueues   = 97;     // BASEPRI_RTQUEUES

// A byte check at an offset of _choose_starting_pset (more) or of the CPU picker (hint).
struct SigAt { size_t off; uint8_t bytes[13]; size_t len; };
// The same in another function, by its symbol.
struct SigIn { const char *function; SigAt at; };

struct Layout {
    const char *name;
    size_t threadAffinitySet;  // thread->affinity_set
    size_t threadLastProc;     // thread->last_processor
    size_t taskPsetHint;       // task->pset_hint
    size_t psetOnlineCount;    // pset->online_processor_count (int)
    size_t nodePsetMap;        // pset_node->pset_map (uint64)
    // Per-pset CPU maps (bit = cpu_id), as the kernel's CPU picker reads them to find an idle primary core:
    size_t psetRecommended;    // pset->recommended_bitmask
    size_t psetIdleCpus;       // pset->cpu_state_map[PROCESSOR_IDLE]
    size_t psetPrimaryMap;     // pset->primary_map (processor_set_primary clears SMT siblings)
    size_t procPrimary;        // processor->processor_primary
    size_t procCpuId;          // processor->cpu_id (int)
    size_t threadCpuUsage;     // thread->cpu_usage (uint32)
    // Bytes of _choose_starting_pset from offset 0; 0x100 = "any byte" (relative displacements).
    const uint16_t *head; size_t headLen;
    size_t callOff;            // e8 rel32 of the get_threadtask call, checked against the symbol
    const SigAt *more; size_t moreLen;
    // The CPU picker's load of the three pset maps above.
    const char *picker; size_t pickerOff; const uint8_t *pick; size_t pickLen;
    // The CPU picker's loads of the hint's processor_primary and cpu_id.
    const SigAt *hint; size_t hintLen;
    // Only for the two optional rules: where the kernel uses cpu_usage and active_thread. Without a
    // match those rules cannot be switched on; the rest works as always.
    const SigIn *work; size_t workLen;
};

// macOS 26.7.2 / 26.7.3 (25G332 / 25G342: the same kernel) and 26.7.4 (25G429). Booted and measured
// on a 5900XT.
static const uint16_t kHead25[] = {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x53, 0x50,         // push rbp; mov rbp,rsp; push r15,r14,rbx,rax
    0x48, 0x8b, 0x86, 0x70, 0x05, 0x00, 0x00,                           // mov rax,[rsi+0x570]
    0x48, 0x85, 0xc0, 0x74, 0x0c,                                       // test rax,rax; jz
    0x48, 0x8b, 0x40, 0x38,                                             // mov rax,[rax+0x38]  aset_pset
    0x45, 0x31, 0xc0,                                                   // xor r8d,r8d
    0xe9, 0x100, 0x100, 0x100, 0x100,                                   // jmp out
    0x4c, 0x8b, 0x86, 0xb8, 0x04, 0x00, 0x00,                           // mov r8,[rsi+0x4b8]
    0x4d, 0x85, 0xc0, 0x74, 0x09,                                       // test r8,r8; jz
    0x49, 0x8b, 0x40, 0x28,                                             // mov rax,[r8+0x28]  processor_set
    0xe9, 0x100, 0x100, 0x100, 0x100,                                   // jmp out
    0x48, 0x89, 0xfb, 0x49, 0x89, 0xd6, 0x49, 0x89, 0xf7, 0x48, 0x89, 0xf7,  // save args; rdi = thread
    0xe8, 0x100, 0x100, 0x100, 0x100,                                   // call _get_threadtask
    0x4c, 0x8b, 0x48, 0x68,                                             // mov r9,[rax+0x68]  pset_hint
};
static const SigAt kMore25[] = {
    { 0x90,  {0x48, 0x8b, 0x88, 0x90, 0x08, 0x00, 0x00, 0x48, 0x8b, 0x59, 0x18}, 11 },  // pset->node, node->pset_map
    { 0xd1,  {0x42, 0x83, 0x7c, 0x19, 0x08, 0x00}, 6 },                                // cmp online_processor_count,0
    { 0xde,  {0x48, 0x8b, 0x4f, 0x18, 0x44, 0x8b, 0x08}, 7 },                          // node->pset_map; pset_id
    { 0x11b, {0x66, 0x83, 0xbe, 0x34, 0x04, 0x00, 0x00, 0x61}, 8 },                    // cmp sched_pri,97
    { 0x20e, {0x49, 0x39, 0x40, 0x28, 0x75, 0x03, 0x4c, 0x89, 0x02}, 9 },              // out: hint only if its pset is the result
};
// _choose_processor_smt + 0x201: mov rbx,[r13+0x30]; mov r8,[r13+0x58]; mov r9,[r13+0x70]; mov rax,r9; and rax,r8
static const uint8_t kPick25[] = {0x49, 0x8b, 0x5d, 0x30, 0x4d, 0x8b, 0x45, 0x58, 0x4d, 0x8b, 0x4d, 0x70,
                                  0x4c, 0x89, 0xc8, 0x4c, 0x21, 0xc0};
static const SigAt kHint25[] = {
    { 0x1c,  {0x4c, 0x8b, 0xb6, 0x18, 0x06, 0x00, 0x00}, 7 },                          // mov r14,[rsi+0x618]  processor_primary
    { 0x97,  {0x41, 0x8b, 0x56, 0x48}, 4 },                                            // mov edx,[r14+0x48]  cpu_id
};
static const SigIn kWork25[] = {
    // add r14d,[rbx+0x4fc]  cpu_usage; mov dword [rbx+0x500],0  cpu_delta
    { "_update_priority", { 0x8c, {0x44, 0x03, 0xb3, 0xfc, 0x04, 0x00, 0x00, 0xc7, 0x83, 0x00, 0x05, 0x00, 0x00}, 13 } },
    { "_set_sched_pri", { 0x112, {0x48, 0x39, 0x78, 0x10, 0x0f, 0x85}, 6 } },          // cmp [rax+0x10],rdi  active_thread
};

// macOS 15.8.2 / 15.8.3 (24H232 / 24H241: the same kernel). Not booted by us.
static const uint16_t kHead24[] = {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x53, 0x50,  // prologue, push r15-r12,rbx,rax
    0x48, 0x89, 0xfb,                                                   // mov rbx,rdi
    0x48, 0x8b, 0x86, 0x68, 0x05, 0x00, 0x00,                           // mov rax,[rsi+0x568]  affinity_set
    0x48, 0x85, 0xc0, 0x74, 0x0f,                                       // test rax,rax; jz
    0x48, 0x83, 0xc0, 0x38, 0x45, 0x31, 0xf6, 0x48, 0x8b, 0x00,         // aset_pset
    0xe9, 0x100, 0x100, 0x100, 0x100,                                   // jmp out
    0x4c, 0x8b, 0xb6, 0xb0, 0x04, 0x00, 0x00,                           // mov r14,[rsi+0x4b0]  last_processor
    0x4d, 0x85, 0xf6, 0x74, 0x0c,                                       // test r14,r14; jz
    0x49, 0x8d, 0x46, 0x28, 0x48, 0x8b, 0x00,                           // processor_set
    0xe9, 0x100, 0x100, 0x100, 0x100,                                   // jmp out
    0x49, 0x89, 0xd7, 0x49, 0x89, 0xf4, 0x48, 0x89, 0xf7,               // save args; rdi = thread
    0xe8, 0x100, 0x100, 0x100, 0x100,                                   // call _get_threadtask
    0x48, 0x8b, 0x78, 0x68,                                             // mov rdi,[rax+0x68]  pset_hint
};
static const SigAt kMore24[] = {
    { 0x90,  {0x48, 0x8b, 0x88, 0x90, 0x08, 0x00, 0x00, 0x4c, 0x8b, 0x51, 0x20}, 11 },  // pset->node, node->pset_map
    { 0xd6,  {0x83, 0x78, 0x04, 0x00}, 4 },                                            // cmp online_processor_count,0
    { 0xe1,  {0x48, 0x8b, 0x4b, 0x20, 0x8b, 0x38}, 6 },                                // node->pset_map; pset_id
    { 0x179, {0x66, 0x83, 0xbe, 0x34, 0x04, 0x00, 0x00, 0x61}, 8 },                    // cmp sched_pri,97
    { 0x269, {0x49, 0x39, 0x46, 0x28, 0x75, 0x03, 0x4c, 0x89, 0x32}, 9 },              // out: hint only if its pset is the result
};
// _choose_processor_smt + 0x1ac: mov rcx,[rdx+0x70]; and rcx,[rdx+0x58]; and rcx,[rdx+0x30]
static const uint8_t kPick24[] = {0x48, 0x8b, 0x4a, 0x70, 0x48, 0x23, 0x4a, 0x58, 0x48, 0x23, 0x4a, 0x30};
static const SigAt kHint24[] = {
    { 0x21,  {0x48, 0x8b, 0x86, 0x88, 0x05, 0x00, 0x00}, 7 },                          // mov rax,[rsi+0x588]  processor_primary
    { 0x7d,  {0x8b, 0x50, 0x48}, 3 },                                                  // mov edx,[rax+0x48]  cpu_id
};
static const SigIn kWork24[] = {
    // add r14d,[rbx+0x4f4]  cpu_usage; mov dword [rbx+0x4f8],0  cpu_delta
    { "_update_priority", { 0x96, {0x44, 0x03, 0xb3, 0xf4, 0x04, 0x00, 0x00, 0xc7, 0x83, 0xf8, 0x04, 0x00, 0x00}, 13 } },
    { "_set_sched_pri", { 0x113, {0x48, 0x39, 0x78, 0x10, 0x0f, 0x85}, 6 } },          // cmp [rax+0x10],rdi  active_thread
};

// macOS 14.8.9 (23J631). Not booted by us. No choose_processor_smt in this kernel: choose_processor
// makes the same idle-primary test.
static const uint16_t kHead23[] = {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x53, 0x50,  // prologue, push r15-r12,rbx,rax
    0x48, 0x89, 0xd3, 0x49, 0x89, 0xf4, 0x49, 0x89, 0xff,               // save args
    0x48, 0x8b, 0x86, 0x70, 0x05, 0x00, 0x00,                           // mov rax,[rsi+0x570]  affinity_set
    0x48, 0x85, 0xc0, 0x74, 0x0f,                                       // test rax,rax; jz
    0x48, 0x83, 0xc0, 0x38, 0x45, 0x31, 0xed, 0x4c, 0x8b, 0x30,         // aset_pset
    0xe9, 0x100, 0x100, 0x100, 0x100,                                   // jmp out
    0x4d, 0x8b, 0xac, 0x24, 0xb8, 0x04, 0x00, 0x00,                     // mov r13,[r12+0x4b8]  last_processor
    0x4d, 0x85, 0xed, 0x74, 0x0c,                                       // test r13,r13; jz
    0x49, 0x8d, 0x45, 0x28, 0x4c, 0x8b, 0x30,                           // processor_set
    0xe9, 0x100, 0x100, 0x100, 0x100,                                   // jmp out
    0x4c, 0x89, 0xe7,                                                   // rdi = thread
    0xe8, 0x100, 0x100, 0x100, 0x100,                                   // call _get_threadtask
    0x48, 0x8b, 0x40, 0x70,                                             // mov rax,[rax+0x70]  pset_hint
};
static const SigAt kMore23[] = {
    { 0x90,  {0x49, 0x8b, 0x8e, 0x98, 0x08, 0x00, 0x00, 0x48, 0x8b, 0x79, 0x28}, 11 },  // pset->node, node->pset_map
    { 0xd4,  {0x41, 0x83, 0x7e, 0x04, 0x00}, 5 },                                      // cmp online_processor_count,0
    { 0xe5,  {0x49, 0x8b, 0x47, 0x28, 0x41, 0x8b, 0x0e}, 7 },                          // node->pset_map; pset_id
    { 0x176, {0x41, 0x0f, 0xb7, 0x8c, 0x24, 0x34, 0x04, 0x00, 0x00, 0x66, 0x83, 0xf9, 0x61}, 13 },  // sched_pri vs 97
    { 0x296, {0x4d, 0x39, 0x75, 0x28, 0x75, 0x03, 0x4c, 0x89, 0x2b}, 9 },              // out: hint only if its pset is the result
};
// _choose_processor + 0x60e: mov rcx,[rbx+0x58]; mov r8,[rbx+0x80]; mov rdi,[rbx+0x98]
static const uint8_t kPick23[] = {0x48, 0x8b, 0x4b, 0x58, 0x4c, 0x8b, 0x83, 0x80, 0x00, 0x00, 0x00,
                                  0x48, 0x8b, 0xbb, 0x98, 0x00, 0x00, 0x00};
static const SigAt kHint23[] = {
    { 0x21,  {0x4c, 0x8b, 0xbe, 0x88, 0x05, 0x00, 0x00}, 7 },                          // mov r15,[rsi+0x588]  processor_primary
    { 0x89,  {0x41, 0x8b, 0x57, 0x4c}, 4 },                                            // mov edx,[r15+0x4c]  cpu_id
};
static const SigIn kWork23[] = {
    // add r14d,[rbx+0x4fc]  cpu_usage; mov dword [rbx+0x500],0  cpu_delta
    { "_update_priority", { 0x92, {0x44, 0x03, 0xb3, 0xfc, 0x04, 0x00, 0x00, 0xc7, 0x83, 0x00, 0x05, 0x00, 0x00}, 13 } },
    { "_set_sched_pri", { 0xff, {0x48, 0x39, 0x5f, 0x10, 0x0f, 0x85}, 6 } },           // cmp [rdi+0x10],rbx  active_thread
};

static const Layout kLayouts[] = {
    { "macOS 26.7.2-26.7.4 (25G332/25G342/25G429)", 0x570, 0x4b8, 0x68, 0x8, 0x18, 0x30, 0x58, 0x70, 0x618, 0x48, 0x4fc,
      kHead25, arrsize(kHead25), 0x43, kMore25, arrsize(kMore25), "_choose_processor_smt", 0x201, kPick25, arrsize(kPick25),
      kHint25, arrsize(kHint25), kWork25, arrsize(kWork25) },
    { "macOS 15.8.2-15.8.3 (24H232/24H241)", 0x568, 0x4b0, 0x68, 0x4, 0x20, 0x30, 0x58, 0x70, 0x588, 0x48, 0x4f4,
      kHead24, arrsize(kHead24), 0x4d, kMore24, arrsize(kMore24), "_choose_processor_smt", 0x1ac, kPick24, arrsize(kPick24),
      kHint24, arrsize(kHint24), kWork24, arrsize(kWork24) },
    { "macOS 14.8.9 (23J631)", 0x570, 0x4b8, 0x70, 0x4, 0x28, 0x58, 0x80, 0x98, 0x588, 0x4c, 0x4fc,
      kHead23, arrsize(kHead23), 0x4e, kMore23, arrsize(kMore23), "_choose_processor", 0x60e, kPick23, arrsize(kPick23),
      kHint23, arrsize(kHint23), kWork23, arrsize(kWork23) },
};
// The layout in use: the one whose bytes matched at install (the user-space tests set it directly).
static Layout gL = kLayouts[0];

// ---- State ---------------------------------------------------------------------------------------
using choose_starting_pset_t = void *(*)(void *node, void *thread, void **processor_hint);
using get_threadtask_t = void *(*)(void *thread);
using cpu_number_t = int (*)(void);

static choose_starting_pset_t gOrg;
static get_threadtask_t gGetThreadTask;
static cpu_number_t gCpuNumber;
static void *gKernelTask;
// Psets by id, filled with every usable pset the hook sees go through the kernel's own decisions
// (the original's result and task->pset_hint). Psets are never freed. pset_array is not used: at
// install time its entry for the second pset did not hold that pset yet (first 0.2.0 boot).
static void *gSeenPset[64];
static int gMode = 1;
static int gState;          // 0 not run, 1 installed, 2 symbol missing, 3 layout mismatch, 4 route failed, 5 one pset only
static int gPsets;

// Counters. The hook runs on every placement (every wakeup), at splsched on one CPU, so each CPU
// counts in its own cache line: no shared line bouncing between the CCDs.
//   placed: placements the kext decided (user threads, not realtime, no affinity set)
//   kept:   the kernel would have started in another pset; the kext started in the home pset
//   same:   the kernel's choice already was the home pset
//   homes:  processes that got their home pset
//   full:   the home pset had no idle primary core, so the kernel's choice was kept
//   best:   placements sent to the best idle core by rank
//   better: processes with one thread at work that borrowed the better CCD
//   rested: processes that woke up after a rest and got a quieter home
struct alignas(64) CpuCounters { uint64_t placed, kept, same, homes, full, best, better, rested; };
static constexpr int kMaxCpus = 256;
static CpuCounters gCount[kMaxCpus];

// Home pset per task. One 64-bit word per slot: (task pointer << 8) | (pset_id + 1), plus kLent while
// the process has the better CCD on loan. Kernel pointers have their top 8 bits set, so the shift
// loses nothing. Lock-free (CAS on empty slots).
// gUsed goes with it: bits 0-31 are the last tick with a placement of the task. With the ranking in
// use, bits 36-63 say whose they were, the tag of the thread while it is one thread and 0 once it is
// several, and bits 32-35 count the looks in a row that spoke for a change of CCD (lend()). A slot is
// written a few times a tick at most. A dead process stops, so when a probe window is full the oldest
// slot goes first. All of it is a hint; a torn order of writes just evicts a different slot or takes
// two threads for one until the next tick.
static constexpr size_t kSlots = 16384;
static constexpr size_t kProbe = 8;
static constexpr uint64_t kLent = 0x80;
static constexpr uint32_t kWhoMask = 0x0fffffff;
static uint64_t gHome[kSlots];
static uint64_t gUsed[kSlots];

// A tick is 2^28 TSC counts, 57 to 93 ms on Ryzen (81 ms at 3.3 GHz). The bare counter: the hook runs
// on every wakeup and mach_absolute_time() was more than half of its cost. It starts again after S3,
// which only makes everything look rested, as it is.
#ifndef CCD_NOW  // the user-space test build replaces the clock
static inline uint64_t tsc() {
    uint32_t low, high;
    __asm__ volatile("rdtsc" : "=a"(low), "=d"(high));
    return static_cast<uint64_t>(high) << 32 | low;
}
#define CCD_NOW() tsc()
#endif
static constexpr int kTickShift = 28;
static inline uint32_t tickNow() { return static_cast<uint32_t>(CCD_NOW() >> kTickShift); }
// Ticks from `then` to `now`. Another CPU can have stored the next tick between this one's look at the
// clock and its look at the slot: that is no time at all, not 2^32 ticks.
static inline uint32_t ticksSince(uint32_t now, uint64_t then) {
    const uint32_t ticks = now - static_cast<uint32_t>(then);
    return ticks == UINT32_MAX ? 0 : ticks;
}

static uint64_t gTscHz = 3300000000ULL;   // replaced by xnu's own number at install
static uint32_t ticksFor(int ms) {
    // Rounded up and one more: a tick that has just begun must not count as a whole one.
    const uint64_t counts = static_cast<uint64_t>(ms) * (gTscHz / 1000);
    return static_cast<uint32_t>((counts + (1ULL << kTickShift) - 1) >> kTickShift) + 1;
}

// The rest after which a process may get another home, and the one that ends a loan.
static int gRestMs;
static uint32_t gRestTicks;               // 0: never
static void setRest(int ms) {
    gRestTicks = ms == 0 ? 0 : ticksFor(ms);
    gRestMs = ms;
}
static constexpr int kLoanRestMs = 1000;
static uint32_t gLoanRestTicks = 14;      // set at install

// The core ranking, by CPU number: the firmware's highest performance of each core. Written once by
// takeRanking(), then gRanked (the number of CPUs) is stored with release and the hook may read.
static constexpr uint32_t kMaxRanked = 64;    // xnu's CPU maps have 64 bits
static void **gProcessorArray;                // xnu's processor_array
static void *gProcessor[kMaxRanked];
static uint8_t gRankOf[kMaxRanked];
static uint8_t gPrimaryOf[kMaxRanked];        // the CPU number of the core's first thread
static void *gBetterPset;                     // the pset with the best core
static uint32_t gRanked;
static int gRankOn;

// Who works. The kernel says which thread each CPU runs (processor->active_thread), but whose it is
// only behind a pointer that may be freed meanwhile. So while one of the two rules is on, every
// placement notes the process of its thread here: tag of the thread << 32 | tag of the task. A thread
// is placed before it runs, so what a CPU runs is either in the table or not known, and not known
// never speaks for a move.
static constexpr size_t kThreads = 16384;
static uint64_t gOwner[kThreads];
static bool gCanTell;                         // cpu_usage and active_thread are where the layout says
// thread->cpu_usage at half a core. The kernel adds up the CPU time of a thread and keeps 5/8 of the sum
// every 125 ms (update_priority), so a thread that never sleeps settles at 5/3 of 125000000 ns. It
// brings the value up to date right before it asks where to start the thread.
static constexpr uint32_t kHalfCore = 125000000u / 3 * 5 / 2;

static char gLog[1024];
static size_t gLogLen;

static void ccdLog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void ccdLog(const char *fmt, ...) {
    char line[160];
    va_list va;
    va_start(va, fmt);
    vsnprintf(line, sizeof(line), fmt, va);
    va_end(va);
    SYSLOG("ccd", "%s", line);
    size_t n = strlen(line);
    if (gLogLen + n + 2 > sizeof(gLog)) return;
    memcpy(gLog + gLogLen, line, n);
    gLogLen += n;
    gLog[gLogLen++] = '\n';
    gLog[gLogLen] = '\0';
}

template <typename T> static inline T fld(void *p, size_t off) { return *reinterpret_cast<T *>(reinterpret_cast<uint8_t *>(p) + off); }

static inline CpuCounters &counters() {
    int c = gCpuNumber();
    return gCount[static_cast<unsigned>(c) < kMaxCpus ? c : 0];
}

// A pset the kernel would accept as a starting pset: in this node and with CPUs online.
static inline bool psetUsable(void *node, void *pset, uint32_t *idOut) {
    if (pset == nullptr) return false;
    uint32_t id = fld<uint32_t>(pset, kPsetId);
    if (id >= 64 || !(fld<uint64_t>(node, gL.nodePsetMap) & (1ULL << id)) || fld<int32_t>(pset, gL.psetOnlineCount) <= 0)
        return false;
    if (__atomic_load_n(&gSeenPset[id], __ATOMIC_RELAXED) != pset) __atomic_store_n(&gSeenPset[id], pset, __ATOMIC_RELAXED);
    *idOut = id;
    return true;
}

// The pset's CPU maps, read without its lock, as a hint: the recommended CPUs, the idle ones, the
// recommended first threads of a core, and those of them that are idle.
static inline uint64_t mapOf(void *pset, size_t off) {
    return __atomic_load_n(reinterpret_cast<uint64_t *>(reinterpret_cast<uint8_t *>(pset) + off), __ATOMIC_RELAXED);
}
static inline uint64_t cpusOf(void *pset) { return mapOf(pset, gL.psetRecommended); }
static inline uint64_t idleCpus(void *pset) { return mapOf(pset, gL.psetIdleCpus); }
static inline uint64_t primaries(void *pset) { return cpusOf(pset) & mapOf(pset, gL.psetPrimaryMap); }
static inline uint64_t idlePrimaries(void *pset) { return primaries(pset) & idleCpus(pset); }
// More than half of the pset's cores are idle: there is room for more work than what is waking up.
static inline bool quiet(void *pset) {
    return 2 * __builtin_popcountll(idlePrimaries(pset)) > __builtin_popcountll(primaries(pset));
}

// Less than half of them are. In between a process stays where it is.
static inline bool crowded(void *pset) {
    return 2 * __builtin_popcountll(idlePrimaries(pset)) < __builtin_popcountll(primaries(pset));
}

// ---- Who works ---------------------------------------------------------------------------------------
// Threads and tasks are longer than 32 bytes, and 64 GB apart before two of them look alike.
static inline uint32_t tagOf(void *object) { return static_cast<uint32_t>(reinterpret_cast<uint64_t>(object) >> 4) | 1; }
static inline uint64_t &ownerSlot(uint32_t thread) { return gOwner[thread * 0x9E3779B1u >> 18]; }

static inline void noteOwner(void *thread, void *task) {
    const uint32_t tag = tagOf(thread);
    const uint64_t want = static_cast<uint64_t>(tag) << 32 | tagOf(task);
    uint64_t &slot = ownerSlot(tag);
    if (__atomic_load_n(&slot, __ATOMIC_RELAXED) != want) __atomic_store_n(&slot, want, __ATOMIC_RELAXED);
}

// Whether a CPU may be running a thread of the task at this moment, `waking` aside. A thread nobody
// noted counts as one: in doubt a process stays where it is. This reads a line or two of every busy
// CPU, so it comes last, once everything else speaks for a move.
static bool mayRun(void *node, void *task, void *waking) {
    if (gProcessorArray == nullptr) return true;
    for (uint64_t ids = fld<uint64_t>(node, gL.nodePsetMap); ids != 0; ids &= ids - 1) {
        void *pset = __atomic_load_n(&gSeenPset[__builtin_ctzll(ids)], __ATOMIC_RELAXED);
        if (pset == nullptr) return true;
        for (uint64_t busy = cpusOf(pset) & ~idleCpus(pset); busy != 0; busy &= busy - 1) {
            void *processor = __atomic_load_n(&gProcessorArray[__builtin_ctzll(busy)], __ATOMIC_RELAXED);
            if (processor == nullptr) return true;
            // The pointer is compared, never followed.
            void *running = __atomic_load_n(reinterpret_cast<void **>(static_cast<uint8_t *>(processor) + kActiveThread), __ATOMIC_RELAXED);
            if (running == waking) continue;
            const uint32_t tag = tagOf(running);
            const uint64_t owner = __atomic_load_n(&ownerSlot(tag), __ATOMIC_RELAXED);
            if (static_cast<uint32_t>(owner >> 32) != tag || static_cast<uint32_t>(owner) == tagOf(task)) return true;
        }
    }
    return false;
}

// ---- Homes -------------------------------------------------------------------------------------------
struct Home {
    int pset;        // pset id, -1 if none can be kept
    bool assigned;   // just now
    uint32_t rested; // ticks since the last placement of the process, 0 within the same one
    bool alone;      // the first placement of a tick, and this thread made all of the last one with any
    uint32_t looks;  // looks in a row that spoke for a change of CCD, up to that one
    bool lent;       // it has the better CCD on loan
    uint64_t *slot, *used;
    uint64_t word;   // what the slot holds
    uint64_t mark;   // what gUsed got for this tick
};

// The task's home, `proposed` the first time. `tag` stands for the thread, 0 when nobody asks who
// works in a process.
static inline Home homeFor(void *task, uint32_t tag, int proposed) {
    const uint64_t key = reinterpret_cast<uint64_t>(task) << 8;
    const size_t h = static_cast<size_t>((reinterpret_cast<uint64_t>(task) >> 4) * 0x9E3779B97F4A7C15ULL >> 50);
    const uint32_t now = tickNow();
    const uint64_t mine = static_cast<uint64_t>(tag) << 36 | now;
    size_t oldest = h & (kSlots - 1);
    uint32_t oldestAge = 0;
    for (size_t j = 0; j < kProbe; j++) {
        const size_t i = (h + j) & (kSlots - 1);
        uint64_t v = __atomic_load_n(&gHome[i], __ATOMIC_RELAXED);
        if (v == 0) {
            if (proposed < 0) return {-1, false, 0, false, 0, false, nullptr, nullptr, 0, 0};
            uint64_t want = key | static_cast<uint64_t>(proposed + 1);
            if (__atomic_compare_exchange_n(&gHome[i], &v, want, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
                __atomic_store_n(&gUsed[i], mine, __ATOMIC_RELAXED);
                return {proposed, true, 0, false, 0, false, &gHome[i], &gUsed[i], want, mine};
            }
            // Lost the race: v now holds the winner's word, check it below.
        }
        const uint64_t used = __atomic_load_n(&gUsed[i], __ATOMIC_RELAXED);
        if ((v & ~0xffULL) == key) {
            Home home = {static_cast<int>(v & 0x7f) - 1, false, ticksSince(now, used), false, 0, (v & kLent) != 0,
                         &gHome[i], &gUsed[i], v, mine};
            const uint32_t who = static_cast<uint32_t>(used >> 36);
            if (home.rested != 0) {
                home.alone = tag != 0 && who == tag;
                if (home.alone) home.looks = static_cast<uint32_t>(used >> 32) & 0xf;
                __atomic_store_n(&gUsed[i], mine, __ATOMIC_RELAXED);
            } else if (who != tag && who != 0) {
                __atomic_store_n(&gUsed[i], used & 0xffffffff, __ATOMIC_RELAXED);
            }
            return home;
        }
        const uint32_t age = ticksSince(now, used);
        if (age > oldestAge) { oldestAge = age; oldest = i; }
    }
    if (proposed < 0) return {-1, false, 0, false, 0, false, nullptr, nullptr, 0, 0};
    // Probe window full of other tasks: replace the one hit longest ago.
    const uint64_t want = key | static_cast<uint64_t>(proposed + 1);
    __atomic_store_n(&gHome[oldest], want, __ATOMIC_RELAXED);
    __atomic_store_n(&gUsed[oldest], mine, __ATOMIC_RELAXED);
    return {proposed, true, 0, false, 0, false, &gHome[oldest], &gUsed[oldest], want, mine};
}

// Gives the process this home, with or without the better CCD on loan, unless its slot went to
// somebody else meanwhile.
static bool moveHome(Home &home, uint32_t pset, bool lent) {
    uint64_t want = (home.word & ~0xffULL) | (lent ? kLent : 0) | (pset + 1);
    if (!__atomic_compare_exchange_n(home.slot, &home.word, want, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) return false;
    home.word = want;
    home.pset = static_cast<int>(pset);
    home.lent = lent;
    return true;
}

// The most idle of the other psets, if it is quiet; -1 if none is.
static int quietest(void *node, int home) {
    int found = -1, most = 0;
    for (int id = 0; id < 64; id++) {
        void *pset = __atomic_load_n(&gSeenPset[id], __ATOMIC_RELAXED);
        uint32_t check = 0;
        if (id == home || !psetUsable(node, pset, &check) || check != static_cast<uint32_t>(id) || !quiet(pset)) continue;
        const int idle = __builtin_popcountll(idlePrimaries(pset));
        if (idle > most) { most = idle; found = id; }
    }
    return found;
}

// ---- Core ranking ----------------------------------------------------------------------------------
// Points the processor hint at the best idle core of the pset the search starts in. An idle hint
// stays: that core still has the thread's caches. With `settle` it only stays when no idle core is
// clearly better (3 %). choose_processor() takes an idle hint of the starting pset as it is and
// checks it again under the pset lock, so a core that got busy meanwhile is no harm: the search goes
// on as without a hint.
static inline void startOnBest(void *pset, void **processor_hint, uint32_t ranked, bool settle, CpuCounters &c) {
    const uint64_t idle = idlePrimaries(pset);
    if (idle == 0) return;
    uint32_t last = 0;
    if (*processor_hint != nullptr) {
        const uint32_t cpu = fld<uint32_t>(*processor_hint, gL.procCpuId);
        if (cpu >= ranked) return;
        if (idle & (1ULL << gPrimaryOf[cpu])) {
            if (!settle) return;
            last = gRankOf[gPrimaryOf[cpu]];
        }
    }
    uint32_t best = 0, rank = 0;
    for (uint64_t m = idle; m != 0; m &= m - 1) {
        const uint32_t cpu = static_cast<uint32_t>(__builtin_ctzll(m));
        // Of two equal cores the later one: CPU 0 is where xnu itself avoids putting urgent threads.
        if (gRankOf[cpu] >= rank) { rank = gRankOf[cpu]; best = cpu; }
    }
    if (rank - last <= rank / 32) return;
    void *processor = gProcessor[best];
    if (processor == nullptr || fld<void *>(processor, kProcessorSet) != pset) return;
    *processor_hint = processor;
    c.best++;
}

// The better CCD, for a process with one thread at work: more than half a core of CPU time, and no
// other thread of the process placed for kLooks ticks in a row. It is a loan. The process gets it when
// nobody at all was running there at any of those looks, and gives it back when somebody was at every
// one of them, or when it wakes up after a rest. At the change no other thread of the process may be
// running, or it would be split over two CCDs.
// A look is a wakeup of the thread, at no fixed point of what others do. Twelve in a row take a second:
// a CCD where a game runs three quarters of the time looks free at all of them once in twenty million
// tries, and one that only sees short wakeups now and then does within some seconds.
static constexpr uint32_t kLooks = 12;
static_assert(kLooks <= 15, "gUsed has four bits for them");

static void lend(void *node, void *task, void *thread, bool working, Home &home, CpuCounters &c) {
    if (working && home.alone) {
        const uint64_t cpus = cpusOf(gBetterPset);
        const bool empty = cpus != 0 && (cpus & ~idleCpus(gBetterPset)) == 0;
        if (empty == home.lent) return;     // fine as it is: homeFor() has begun a new count
        const uint64_t looks = home.looks + 1 < kLooks ? home.looks + 1 : kLooks;
        __atomic_store_n(home.used, home.mark | looks << 32, __ATOMIC_RELAXED);
        if (looks < kLooks) return;
    } else if (!home.lent || working || home.rested < gLoanRestTicks) {
        return;
    }
    if (mayRun(node, task, thread) || !moveHome(home, static_cast<uint32_t>(home.pset), !home.lent)) return;
    if (home.lent) c.better++;
    __atomic_store_n(home.used, home.mark, __ATOMIC_RELAXED);
}

// ---- Hook ----------------------------------------------------------------------------------------
static void *ccdLegacyFirstPlacement(void *node, void *thread, void **processor_hint);

static void *ccdChooseStartingPset(void *node, void *thread, void **processor_hint) {
    const int mode = gMode;
    if (mode == 0 || thread == nullptr || fld<void *>(thread, gL.threadAffinitySet) != nullptr ||
        fld<int16_t>(thread, kThreadSchedPri) >= kBasePriRtQueues) {
        return gOrg(node, thread, processor_hint);
    }
    if (mode == 2) return ccdLegacyFirstPlacement(node, thread, processor_hint);

    void *task = gGetThreadTask(thread);
    void *orig = gOrg(node, thread, processor_hint);
    const uint32_t ranked = gRankOn ? __atomic_load_n(&gRanked, __ATOMIC_ACQUIRE) : 0;
    const uint32_t rest = gRestTicks;
    if ((ranked | rest) != 0 && task != nullptr) noteOwner(thread, task);
    if (task == nullptr || task == gKernelTask) return orig;

    CpuCounters &c = counters();
    c.placed++;

    uint32_t origId = 0;
    if (!psetUsable(node, orig, &origId)) return orig;
    uint32_t hintId = 0;
    int proposed = psetUsable(node, fld<void *>(task, gL.taskPsetHint), &hintId) ? static_cast<int>(hintId)
                                                                                : static_cast<int>(origId);
    const uint32_t tag = ranked ? tagOf(thread) & kWhoMask : 0;
    Home home = homeFor(task, tag, proposed);
    if (home.assigned) c.homes++;
    uint32_t better = 0;
    const bool lends = ranked && psetUsable(node, gBetterPset, &better) && home.pset != static_cast<int>(better);
    if (!lends) home.lent = false;
    bool settle = false;
    if (home.rested != 0 && home.pset >= 0) {   // the first placement of the process in this tick
        if (ranked) {
            const bool working = fld<uint32_t>(thread, gL.threadCpuUsage) >= kHalfCore;
            settle = working && home.alone;
            if (lends) lend(node, task, thread, working, home, c);
        }
        if (rest != 0 && home.rested >= rest && !home.lent) {
            void *homePset = __atomic_load_n(&gSeenPset[home.pset], __ATOMIC_RELAXED);
            if (homePset != nullptr && crowded(homePset)) {
                const int quieter = quietest(node, home.pset);
                if (quieter >= 0 && !mayRun(node, task, thread) && moveHome(home, static_cast<uint32_t>(quieter), false)) c.rested++;
            }
        }
    }
    const int where = home.lent ? static_cast<int>(better) : home.pset;

    void *start = orig;
    if (where < 0 || static_cast<uint32_t>(where) == origId) {
        c.same++;
    } else {
        void *homePset = __atomic_load_n(&gSeenPset[where], __ATOMIC_RELAXED);
        uint32_t check = 0;
        if (!psetUsable(node, homePset, &check) || check != static_cast<uint32_t>(where)) return orig;
        // Pull to home only while home has an idle primary (physical) core, the same test
        // choose_processor_smt() makes first. An idle SMT sibling of a busy core does not count: when the
        // process fills its CCD (an all-core job) its threads stay where the kernel puts them.
        if (idlePrimaries(homePset) == 0) {
            c.full++;
        } else {
            // The original may have set a processor hint inside its own pset; it does not apply to ours.
            if (processor_hint != nullptr) *processor_hint = nullptr;
            c.kept++;
            start = homePset;
        }
    }
    if (ranked && processor_hint != nullptr) startOnBest(start, processor_hint, ranked, settle, c);
    return start;
}

// 0.1.0: only a thread's first placement, towards the task's current pset_hint.
static void *ccdLegacyFirstPlacement(void *node, void *thread, void **processor_hint) {
    if (fld<void *>(thread, gL.threadLastProc) != nullptr) return gOrg(node, thread, processor_hint);
    void *orig = gOrg(node, thread, processor_hint);
    CpuCounters &c = counters();
    c.placed++;
    void *task = gGetThreadTask(thread);
    void *home = task ? fld<void *>(task, gL.taskPsetHint) : nullptr;
    uint32_t id = 0;
    if (home == nullptr || home == orig || !psetUsable(node, home, &id)) {
        c.same++;
        return orig;
    }
    // The original may have set a processor hint inside its own pset; it does not apply to ours.
    if (processor_hint != nullptr) *processor_hint = nullptr;
    c.kept++;
    return home;
}

// ---- sysctls ---------------------------------------------------------------------------------------
static int ccdModeSysctl SYSCTL_HANDLER_ARGS {
    int v = gMode;
    int err = sysctl_handle_int(oidp, &v, 0, req);
    if (err || !req->newptr) return err;
    if (v < 0 || v > 2) return EINVAL;
    gMode = v;
    return 0;
}
SYSCTL_PROC(_debug, OID_AUTO, ccd_mode, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, nullptr, 0, ccdModeSysctl, "I",
            "AMDCCDScheduler: 1 keeps each process's threads on its CCD, 2 first placement only (0.1.0), 0 off");
// Before a rule is switched on: what it left behind the last time is out of date. A thread noted then
// may be another one's address by now, and a loan is over.
static void beginRule() {
    if (gRankOn) return;
    for (auto &home : gHome) {
        uint64_t v = __atomic_load_n(&home, __ATOMIC_RELAXED);
        if (v & kLent) __atomic_compare_exchange_n(&home, &v, v & ~kLent, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
    }
    if (gRestTicks != 0) return;
    for (auto &owner : gOwner) __atomic_store_n(&owner, 0, __ATOMIC_RELAXED);
}
static int ccdRankSysctl SYSCTL_HANDLER_ARGS {
    int v = gRankOn;
    int err = sysctl_handle_int(oidp, &v, 0, req);
    if (err || !req->newptr) return err;
    if (v < 0 || v > 1) return EINVAL;
    if (v != 0 && !gCanTell) return ENOTSUP;
    if (v != 0) beginRule();
    gRankOn = v;
    return 0;
}
SYSCTL_PROC(_debug, OID_AUTO, ccd_rank, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, nullptr, 0, ccdRankSysctl, "I",
            "AMDCCDScheduler: 1 starts threads on the best idle core by the firmware's ranking, 0 where xnu does");
static int ccdRestSysctl SYSCTL_HANDLER_ARGS {
    int v = gRestMs;
    int err = sysctl_handle_int(oidp, &v, 0, req);
    if (err || !req->newptr) return err;
    if (v != 0 && (v < 100 || v > 60000)) return EINVAL;
    if (v != 0 && !gCanTell) return ENOTSUP;
    if (v != 0) beginRule();
    setRest(v);
    return 0;
}
SYSCTL_PROC(_debug, OID_AUTO, ccd_rest, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED, nullptr, 0, ccdRestSysctl, "I",
            "AMDCCDScheduler: ms of rest after which a process may leave a busy CCD (100 to 60000), 0 never");
SYSCTL_INT(_debug, OID_AUTO, ccd_state, CTLFLAG_RD | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, &gState, 0,
           "AMDCCDScheduler: 0 not run, 1 installed, 2 symbol missing, 3 layout mismatch, 4 route failed, 5 one pset");

static int ccdStatSysctl SYSCTL_HANDLER_ARGS {
    uint64_t placed = 0, kept = 0, same = 0, homes = 0, full = 0, best = 0, better = 0, rested = 0;
    for (const auto &c : gCount) {
        placed += __atomic_load_n(&c.placed, __ATOMIC_RELAXED);
        kept += __atomic_load_n(&c.kept, __ATOMIC_RELAXED);
        same += __atomic_load_n(&c.same, __ATOMIC_RELAXED);
        homes += __atomic_load_n(&c.homes, __ATOMIC_RELAXED);
        full += __atomic_load_n(&c.full, __ATOMIC_RELAXED);
        best += __atomic_load_n(&c.best, __ATOMIC_RELAXED);
        better += __atomic_load_n(&c.better, __ATOMIC_RELAXED);
        rested += __atomic_load_n(&c.rested, __ATOMIC_RELAXED);
    }
    char buf[384];
    // Field names kept from 0.1.0 so older readers still parse: new = placed, nohint = homes. full is new in 0.2.1 (0.2.2: no idle primary core at home).
    // Since 0.4.0: ranked is the number of CPUs with a rank, 0 while the ranking is missing or switched off.
    snprintf(buf, sizeof(buf), "state %d mode %d psets %d new %llu kept %llu same %llu nohint %llu full %llu ranked %u best %llu better %llu rested %llu",
             gState, gMode, gPsets, placed, kept, same, homes, full,
             gRankOn ? __atomic_load_n(&gRanked, __ATOMIC_RELAXED) : 0, best, better, rested);
    return sysctl_handle_string(oidp, buf, 0, req);
}
SYSCTL_PROC(_debug, OID_AUTO, ccd_stat, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, nullptr, 0, ccdStatSysctl,
            "A", "AMDCCDScheduler counters");
static int ccdLogSysctl SYSCTL_HANDLER_ARGS { return sysctl_handle_string(oidp, gLog, 0, req); }
SYSCTL_PROC(_debug, OID_AUTO, ccd_log, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_ANYBODY | CTLFLAG_LOCKED, nullptr, 0, ccdLogSysctl,
            "A", "AMDCCDScheduler log");

// ---- The ranking's way in ----------------------------------------------------------------------------
// One byte per CPU, the higher the better. Every CPU has to be what the layout says it is, in xnu's
// own table; otherwise the ranking is not used at all.
static bool takeRanking(const uint8_t *ranks, size_t cpus) {
    if (gRanked != 0) return false;
    if (gProcessorArray == nullptr || cpus == 0 || cpus > kMaxRanked) {
        ccdLog("core ranking of %zu CPUs not used: %s", cpus, gProcessorArray ? "too many or none" : "no processor_array");
        return false;
    }
    const auto processorAt = [](uint32_t cpu) { return __atomic_load_n(&gProcessorArray[cpu], __ATOMIC_RELAXED); };
    uint32_t best = 0, worst = 0xff, bestCpu = 0;
    for (uint32_t cpu = 0; cpu < cpus; cpu++) {
        void *processor = processorAt(cpu);
        void *primary = processor ? fld<void *>(processor, gL.procPrimary) : nullptr;
        const uint32_t first = primary ? fld<uint32_t>(primary, gL.procCpuId) : kMaxRanked;
        if (ranks[cpu] == 0 || processor == nullptr || fld<uint32_t>(processor, gL.procCpuId) != cpu || first >= cpus ||
            processorAt(first) != primary || fld<void *>(processor, kProcessorSet) == nullptr) {
            ccdLog("core ranking not used: CPU %u is not what this kernel's layout says", cpu);
            return false;
        }
        gProcessor[cpu] = processor;
        gPrimaryOf[cpu] = static_cast<uint8_t>(first);
        gRankOf[cpu] = ranks[cpu];
        if (first != cpu) continue;
        if (ranks[cpu] >= best) { best = ranks[cpu]; bestCpu = cpu; }
        if (ranks[cpu] < worst) worst = ranks[cpu];
    }
    if (best == worst) {
        ccdLog("core ranking not used: every core ranks %u", best);
        return false;
    }
    gBetterPset = fld<void *>(gProcessor[bestCpu], kProcessorSet);
    __atomic_store_n(&gRanked, static_cast<uint32_t>(cpus), __ATOMIC_RELEASE);
    ccdLog("core ranking of %zu CPUs: %u (CPU %u, pset %u) to %u%s", cpus, best, bestCpu, fld<uint32_t>(gBetterPset, kPsetId),
           worst, gRankOn ? "" : ", switched off");
    return true;
}

// AMDRyzenCPUPowerManagement publishes the ranking when it has read it, seconds after this kext is up.
static constexpr const char *kRankingResource = "AMDRyzenCoreRanking";
static bool rankingPublished(void *, void *, IOService *resources, IONotifier *notifier) {
    OSObject *property = resources->copyProperty(kRankingResource);
    if (OSData *data = OSDynamicCast(OSData, property)) {
        takeRanking(static_cast<const uint8_t *>(data->getBytesNoCopy()), data->getLength());
        notifier->remove();   // once: the ranking never changes
    }
    OSSafeReleaseNULL(property);
    return true;
}
static void awaitRanking() {
    OSDictionary *matching = IOService::resourceMatching(kRankingResource);
    if (matching == nullptr) return;
    IOService::addMatchingNotification(gIOPublishNotification, matching, rankingPublished, nullptr);
    matching->release();
}

// ---- Install ---------------------------------------------------------------------------------------
// True if the kernel's bytes match `L`; otherwise `why` says where they differ.
static bool layoutMatches(const Layout &L, mach_vm_address_t fn, mach_vm_address_t getThreadTask, mach_vm_address_t picker,
                          char *why, size_t whyLen) {
    if (!picker) {
        snprintf(why, whyLen, "no %s", L.picker + 1);
        return false;
    }
    const uint8_t *p = reinterpret_cast<const uint8_t *>(fn);
    for (size_t i = 0; i < L.headLen; i++) {
        if (L.head[i] <= 0xff && p[i] != L.head[i]) {
            snprintf(why, whyLen, "byte 0x%zx is %02x, expected %02x", i, p[i], L.head[i]);
            return false;
        }
    }
    int32_t rel;
    memcpy(&rel, p + L.callOff + 1, sizeof(rel));
    mach_vm_address_t target = fn + L.callOff + 5 + static_cast<mach_vm_address_t>(static_cast<int64_t>(rel));
    if (target != getThreadTask) {
        snprintf(why, whyLen, "call at 0x%zx is not get_threadtask", L.callOff);
        return false;
    }
    for (size_t i = 0; i < L.moreLen; i++) {
        if (memcmp(p + L.more[i].off, L.more[i].bytes, L.more[i].len) != 0) {
            snprintf(why, whyLen, "bytes at 0x%zx differ", L.more[i].off);
            return false;
        }
    }
    if (memcmp(reinterpret_cast<const uint8_t *>(picker) + L.pickerOff, L.pick, L.pickLen) != 0) {
        snprintf(why, whyLen, "%s bytes at 0x%zx differ", L.picker + 1, L.pickerOff);
        return false;
    }
    for (size_t i = 0; i < L.hintLen; i++) {
        if (memcmp(reinterpret_cast<const uint8_t *>(picker) + L.hint[i].off, L.hint[i].bytes, L.hint[i].len) != 0) {
            snprintf(why, whyLen, "%s bytes at 0x%zx differ", L.picker + 1, L.hint[i].off);
            return false;
        }
    }
    return true;
}

static void ccdInstall(KernelPatcher &patcher) {
    PE_parse_boot_argn("ccdmode", &gMode, sizeof(gMode));
    if (gMode < 0 || gMode > 2) gMode = 1;
    PE_parse_boot_argn("ccdrank", &gRankOn, sizeof(gRankOn));
    if (gRankOn < 0 || gRankOn > 1) gRankOn = 0;
    PE_parse_boot_argn("ccdrest", &gRestMs, sizeof(gRestMs));
    if (gRestMs != 0 && (gRestMs < 100 || gRestMs > 60000)) gRestMs = 0;
    sysctl_register_oid(&sysctl__debug_ccd_mode);
    sysctl_register_oid(&sysctl__debug_ccd_rank);
    sysctl_register_oid(&sysctl__debug_ccd_rest);
    sysctl_register_oid(&sysctl__debug_ccd_state);
    sysctl_register_oid(&sysctl__debug_ccd_stat);
    sysctl_register_oid(&sysctl__debug_ccd_log);

    auto solve = [&patcher](const char *name) {
        mach_vm_address_t a = patcher.solveSymbol(KernelPatcher::KernelID, name);
        patcher.clearError();
        return a;
    };
    mach_vm_address_t fn = solve("_choose_starting_pset");
    mach_vm_address_t gtt = solve("_get_threadtask");
    auto kernelTask = reinterpret_cast<void **>(solve("_kernel_task"));
    mach_vm_address_t cpuNum = solve("_cpu_number");
    // Pset count: sched_num_psets on macOS 26; older kernels have no such variable, so the psets in the
    // boot node are counted (pset_node0's pset_map, filled when the CPU topology is built at boot).
    auto numPsets = reinterpret_cast<uint32_t *>(solve("_sched_num_psets"));
    void *node0 = reinterpret_cast<void *>(solve("_pset_node0"));
    if (auto tscFreq = reinterpret_cast<uint64_t *>(solve("_tscFreq")); tscFreq && *tscFreq >= 1000000000ULL) gTscHz = *tscFreq;
    setRest(gRestMs);
    gLoanRestTicks = ticksFor(kLoanRestMs);
    if (!fn || !gtt || !kernelTask || !cpuNum || (!numPsets && !node0)) {
        gState = 2;
        ccdLog("symbols: choose_starting_pset %s, get_threadtask %s, kernel_task %s, cpu_number %s, pset count %s",
               fn ? "ok" : "missing", gtt ? "ok" : "missing", kernelTask ? "ok" : "missing", cpuNum ? "ok" : "missing",
               (numPsets || node0) ? "ok" : "missing");
        return;
    }

    char why[arrsize(kLayouts)][96] = {};
    const Layout *found = nullptr;
    for (size_t i = 0; i < arrsize(kLayouts) && !found; i++) {
        if (layoutMatches(kLayouts[i], fn, gtt, solve(kLayouts[i].picker), why[i], sizeof(why[i]))) found = &kLayouts[i];
    }
    if (!found) {
        gState = 3;
        for (size_t i = 0; i < arrsize(kLayouts); i++) ccdLog("%s: %s", kLayouts[i].name, why[i]);
        ccdLog("choose_starting_pset matches no known layout: hook not installed");
        return;
    }
    gL = *found;

    gCanTell = true;
    for (size_t i = 0; i < gL.workLen && gCanTell; i++) {
        const SigIn &sig = gL.work[i];
        const mach_vm_address_t at = solve(sig.function);
        if (at && memcmp(reinterpret_cast<const uint8_t *>(at) + sig.at.off, sig.at.bytes, sig.at.len) == 0) continue;
        gCanTell = false;
        ccdLog("ccd_rank and ccd_rest stay off: %s is not as expected", sig.function + 1);
    }
    if (!gCanTell) {
        gRankOn = 0;
        setRest(0);
    }

    gPsets = numPsets ? static_cast<int>(*numPsets) : __builtin_popcountll(fld<uint64_t>(node0, gL.nodePsetMap));
    if (gPsets < 2) {
        gState = 5;
        ccdLog("%d processor set: one L3, nothing to keep together", gPsets);
        return;
    }
    if (gPsets > 64) {
        gState = 3;
        ccdLog("%d processor sets: more than the 64 this build handles", gPsets);
        return;
    }
    if (*kernelTask == nullptr) {
        gState = 2;
        ccdLog("kernel_task not set yet: hook not installed");
        return;
    }

    gGetThreadTask = reinterpret_cast<get_threadtask_t>(gtt);
    gCpuNumber = reinterpret_cast<cpu_number_t>(cpuNum);
    gKernelTask = *kernelTask;
    // routeMultiple, not routeFunction: Lilu stores the original in gOrg BEFORE it writes the jump
    // (kern_patcher.cpp routeFunctionInternal, "to avoid null pointer dereference"). With routeFunction
    // gOrg was set after the route was live, and a CPU entering the hook in between called a null pointer.
    KernelPatcher::RouteRequest req("_choose_starting_pset", ccdChooseStartingPset, gOrg);
    // Lilu can report the route as done with gOrg written and no jump in place (a failed patch
    // allocation or memory protection change after the trampoline): it leaves the error code set then.
    patcher.clearError();
    if (!patcher.routeMultiple(KernelPatcher::KernelID, &req, 1) || !gOrg
        || patcher.getError() != KernelPatcher::Error::NoError) {
        gState = 4;
        ccdLog("routeMultiple failed (%d)", static_cast<int>(patcher.getError()));
        patcher.clearError();
        return;
    }
    if (req.from != fn) ccdLog("warning: routed %llx, checked %llx", (unsigned long long)req.from, (unsigned long long)fn);
    gState = 1;
    ccdLog("installed: %s layout, %d processor sets, mode %d", gL.name, gPsets, gMode);
    gProcessorArray = reinterpret_cast<void **>(solve("_processor_array"));
    awaitRanking();
}

static const char *bootargOff[] {"-ccdoff"};
static const char *bootargDebug[] {"-ccddbg"};

PluginConfiguration ADDPR(config) {
    xStringify(PRODUCT_NAME),
    parseModuleVersion(xStringify(MODULE_VERSION)),
    LiluAPI::AllowNormal,
    bootargOff, arrsize(bootargOff),
    bootargDebug, arrsize(bootargDebug),
    nullptr, 0,
    KernelVersion::Sonoma,
    KernelVersion::Tahoe,
    []() { lilu.onPatcherLoadForce([](void *, KernelPatcher &patcher) { ccdInstall(patcher); }); },
};
