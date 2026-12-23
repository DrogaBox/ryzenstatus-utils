// Runs the real pmAMDRyzen.c in user space: the CPU-choice hook, and the idle
// loop that feeds it. The kernel headers it asks for are the empty ones in
// stub/, and its inline assembly (cli, sti, hlt) becomes a call to testAsm(),
// which is where a "core" sleeps until its interrupt.

#include <mach/mach_types.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define kernel_resolver_h
#define KERNEL_PRIVATE
#define __asm__ testAsm
#define volatile(...) (#__VA_ARGS__)
static void testAsm(const char *text);
static void IOLog(const char *format, ...) { (void)format; }
static int PE_parse_boot_argn(const char *name, void *value, int size) { (void)name; (void)value; (void)size; return 0; }
static uint64_t rdtsc64(void);
static uint8_t inb(uint16_t port);

#include "../pmAMDRyzen.c"

#undef __asm__
#undef volatile

pmRyzen_symtable_t pmRyzen_symtable;
void pmKextRegister(uint32_t version, pmDispatch_t *functions, pmCallBacks_t *callbacks) { (void)version; (void)functions; (void)callbacks; }
void pmRyzen_wrmsr_safe(void *handle, uint32_t addr, uint64_t value) { (void)handle; (void)addr; (void)value; }
uint64_t pmRyzen_rdmsr_safe(void *handle, uint32_t addr) { (void)handle; (void)addr; return 0; }
void mp_rendezvous_no_intrs(void (*action)(void *), void *arg) { action(arg); }

static int gCPU;
static int gChecks, gFailures;
static uint64_t gTSC = 1000;
static void (*gWhileAsleep)(void);

int cpu_number(void) { return gCPU; }
static uint64_t rdtsc64(void) { return gTSC += 10; }
static void sleepNow(void) { if (gWhileAsleep) gWhileAsleep(); }
static uint8_t inb(uint16_t port) { (void)port; sleepNow(); return 0; }
static void testAsm(const char *text) { if (strstr(text, "hlt")) sleepNow(); }

#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

enum { kCPUs = 32 };
static x86_lcpu_t gLCPU[kCPUs];

static void setUp(void) {
    memset(pmRyzen_cpus, 0, sizeof(pmRyzen_cpus));
    for (int i = 0; i < kCPUs; i++) {
        gLCPU[i].cpu_num = i;
        pmRyzen_cpunum_to_lcpu[i] = &gLCPU[i];
        pmRyzen_cpus[i].cpu_awake = 0;
    }
    pmRyzen_effective_timetsc = UINT64_MAX;
    pmRyzen_last_woken_cpu = 0;
    gWhileAsleep = NULL;
}

static void wake(int cpu) { gCPU = cpu; pmRyzen_machine_idle(0); }

static int gAnswer;
static void chooseWhileAsleep(void) { gAnswer = pmRyzen_choose_cpu(0, 15, gCPU); }

static void testDefaultIsTheThreadsOwnCore(void) {
    setUp();
    CHECK(pmRyzen_wake_core == PMRYZEN_WAKE_OWN, "the thread's own core is the default");
    wake(4);    // core 4 left idle last and is running something
    for (int cpu = 0; cpu < kCPUs; cpu++) {
        const int low = cpu < 16 ? 0 : 16;
        CHECK(pmRyzen_choose_cpu(low, low + 15, cpu) == cpu, "asleep core %d stays the answer", cpu);
        pmRyzen_cpus[cpu].cpu_awake = 1;
        CHECK(pmRyzen_choose_cpu(low, low + 15, cpu) == cpu, "awake core %d stays the answer", cpu);
    }
    CHECK(pmRyzen_choose_cpu(0, 15, -1) == -1, "no last core: the choice is left to xnu");
    CHECK(pmRyzen_choose_cpu(-1, -1, 7) == 7, "no processor set");

    // The core's own timer or device interrupt wakes the thread while the
    // core is still inside the idle routine.
    gWhileAsleep = chooseWhileAsleep;
    wake(9);
    CHECK(gAnswer == 9, "a core woken by its own interrupt keeps the thread, got %d", gAnswer);
}

static void testIdleLoopWritesNothingShared(void) {
    setUp();
    pmRyzen_last_woken_cpu = 0xABCD;
    for (int cpu = 0; cpu < kCPUs; cpu++) wake(cpu);
    CHECK(pmRyzen_last_woken_cpu == 0xABCD, "no core writes the shared line on a wake");
    CHECK(((uintptr_t)&pmRyzen_last_woken_cpu & 63) == 0, "the shared word starts its own cache line");
    pmRyzen_c6_port = 0x414;
    wake(3);
    pmRyzen_c6_port = 0;
    CHECK(pmRyzen_last_woken_cpu == 0xABCD, "nor through the CC6 path");
    CHECK(pmRyzen_cpus[3].cpu_awake == 1, "the core is marked awake after idle");
    CHECK(pmRyzen_cpus[3].eff_idleacc > 0, "idle time is still counted");
}

static void testOldChoiceBehindTheSwitch(void) {
    setUp();
    pmRyzen_wake_core = PMRYZEN_WAKE_LAST_AWAKE;
    wake(4);
    CHECK(pmRyzen_last_woken_cpu == 4, "the old way records the core that woke");
    CHECK(pmRyzen_choose_cpu(0, 15, 9) == 4, "asleep core 9: the last awake one");
    CHECK(pmRyzen_choose_cpu(16, 31, 20) == 20, "the last awake core is in the other set");
    CHECK(pmRyzen_choose_cpu(0, 15, -1) == 4, "no last core: the last awake one");
    pmRyzen_cpus[9].cpu_awake = 1;
    CHECK(pmRyzen_choose_cpu(0, 15, 9) == 9, "an awake core is kept");
    pmRyzen_cpus[9].cpu_awake = 0;
    pmRyzen_cpus[4].cpu_awake = 0;
    CHECK(pmRyzen_choose_cpu(0, 15, 9) == 9, "nobody awake: the thread's own core");
    pmRyzen_last_woken_cpu = 5000;
    CHECK(pmRyzen_choose_cpu(0, 9999, 9) == 9, "a CPU number out of the table is never used");

    pmRyzen_cpus[4].cpu_awake = 1;
    pmRyzen_last_woken_cpu = 4;
    pmRyzen_wake_core = PMRYZEN_WAKE_OWN;
    CHECK(pmRyzen_choose_cpu(0, 15, 9) == 9, "the switch acts on the next wake");
}

int main(void) {
    testDefaultIsTheThreadsOwnCore();
    testIdleLoopWritesNothingShared();
    testOldChoiceBehindTheSwitch();
    printf("wake core: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
