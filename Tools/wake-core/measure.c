// Measurements for Tools/wake-core/compare.zsh. Each prints one line of
// "name value" pairs.
//
//   measure same <wakes>            a normal thread sleeps 1 ms at a time: how often it wakes on the
//                                   CPU it slept on, and how long its first pass over 256 KiB takes
//                                   (the caches it finds, or does not)
//   measure timer <seconds> <busy>  a real-time thread wakes every 2.9 ms, like an audio device with
//                                   128 frames at 44.1 kHz, with <busy> threads computing beside it
//   measure signal <seconds> <busy> the same thread, woken by a semaphore from another thread
//   measure watts <seconds>         average package power, from the SMC key the CPU kext publishes
//
// Build: clang -O2 measure.c -framework IOKit -framework CoreFoundation -o measure

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static mach_timebase_info_data_t gTimebase;
static double toMicroseconds(uint64_t ticks) { return (double)ticks * gTimebase.numer / gTimebase.denom / 1000.0; }
static uint64_t fromMicroseconds(double us) { return (uint64_t)(us * 1000.0 * gTimebase.denom / gTimebase.numer); }

static int byValue(const void *a, const void *b) {
    const double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}
static double percentile(const double *sorted, size_t n, double p) {
    size_t i = (size_t)(p / 100.0 * (double)(n - 1) + 0.5);
    return sorted[i < n ? i : n - 1];
}

static size_t cpuNow(void) {
    size_t cpu = 0;
    pthread_cpu_number_np(&cpu);
    return cpu;
}

// MARK: normal thread

static int same(int wakes) {
    enum { kBytes = 256 * 1024, kLine = 64 };
    unsigned char *data = NULL;
    if (wakes < 1 || posix_memalign((void **)&data, 4096, kBytes)) return 1;
    memset(data, 1, kBytes);
    double *touch = calloc((size_t)wakes, sizeof(double));
    int stayed = 0;
    volatile unsigned sum = 0;
    for (int i = 0; i < wakes; i++) {
        for (int j = 0; j < kBytes; j += kLine) sum += data[j]++;
        const size_t before = cpuNow();
        usleep(1000);
        const size_t after = cpuNow();
        const uint64_t t0 = mach_absolute_time();
        for (int j = 0; j < kBytes; j += kLine) sum += data[j]++;
        touch[i] = toMicroseconds(mach_absolute_time() - t0);
        stayed += before == after;
    }
    qsort(touch, (size_t)wakes, sizeof(double), byValue);
    printf("same_cpu_percent %.1f first_pass_us_p50 %.1f first_pass_us_p90 %.1f\n",
           100.0 * stayed / wakes, percentile(touch, (size_t)wakes, 50), percentile(touch, (size_t)wakes, 90));
    free(touch);
    free(data);
    return 0;
}

// MARK: real-time thread

static const double kPeriodUs = 128.0 / 44100.0 * 1e6;
static _Atomic int gStop;

static void *compute(void *arg) {
    (void)arg;
    volatile double x = 1.0;
    while (!atomic_load_explicit(&gStop, memory_order_relaxed)) for (int i = 0; i < 1000; i++) x = x * 1.0000001 + 0.1;
    return NULL;
}

struct Audio {
    int cycles;
    semaphore_t semaphore;          // 0: wakes by its own timer
    _Atomic uint64_t signalled;
    double *delay;
    int stayed;
    int policyError;
};

static void *audio(void *arg) {
    struct Audio *a = arg;
    thread_time_constraint_policy_data_t policy = {
        .period = (uint32_t)fromMicroseconds(kPeriodUs),
        .computation = (uint32_t)fromMicroseconds(300),
        .constraint = (uint32_t)fromMicroseconds(1500),
        .preemptible = 1,
    };
    a->policyError = thread_policy_set(mach_thread_self(), THREAD_TIME_CONSTRAINT_POLICY,
                                       (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    uint64_t next = mach_absolute_time() + fromMicroseconds(kPeriodUs);
    for (int i = 0; i < a->cycles; i++) {
        const size_t before = cpuNow();
        uint64_t due;
        if (a->semaphore) {
            semaphore_wait(a->semaphore);
            due = atomic_load(&a->signalled);
        } else {
            mach_wait_until(next);
            due = next;
            next += fromMicroseconds(kPeriodUs);
        }
        const uint64_t now = mach_absolute_time();
        a->delay[i] = now > due ? toMicroseconds(now - due) : 0;
        a->stayed += before == cpuNow();
        // About 100 us of work, as a small audio graph would do.
        const uint64_t until = now + fromMicroseconds(100);
        while (mach_absolute_time() < until) { }
    }
    return NULL;
}

static int realTime(double seconds, int busy, int bySignal) {
    struct Audio a = { .cycles = (int)(seconds * 1e6 / kPeriodUs) };
    if (a.cycles < 1 || busy < 0 || busy > 256) return 1;
    a.delay = calloc((size_t)a.cycles, sizeof(double));
    if (bySignal && semaphore_create(mach_task_self(), &a.semaphore, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS) return 1;
    pthread_t load[256], thread;
    for (int i = 0; i < busy; i++) pthread_create(&load[i], NULL, compute, NULL);
    usleep(200000);
    pthread_create(&thread, NULL, audio, &a);
    if (bySignal) {
        usleep(20000);
        for (int i = 0; i < a.cycles; i++) {
            usleep((useconds_t)kPeriodUs);
            atomic_store(&a.signalled, mach_absolute_time());
            semaphore_signal(a.semaphore);
        }
    }
    pthread_join(thread, NULL);
    atomic_store(&gStop, 1);
    for (int i = 0; i < busy; i++) pthread_join(load[i], NULL);
    if (a.policyError) { fprintf(stderr, "no real-time policy: %d\n", a.policyError); return 1; }
    int late = 0;
    for (int i = 0; i < a.cycles; i++) late += a.delay[i] > 500;
    qsort(a.delay, (size_t)a.cycles, sizeof(double), byValue);
    printf("wake_us_p50 %.1f wake_us_p99 %.1f wake_us_max %.1f late_over_500us %d same_cpu_percent %.1f\n",
           percentile(a.delay, (size_t)a.cycles, 50), percentile(a.delay, (size_t)a.cycles, 99),
           a.delay[a.cycles - 1], late, 100.0 * a.stayed / a.cycles);
    free(a.delay);
    return 0;
}

// MARK: power

// The AppleSMC user client's fixed 80-byte message.
struct SMCMessage {
    uint32_t key;
    uint8_t version[8];
    uint8_t limits[16];
    uint32_t dataSize, dataType;
    uint8_t dataAttributes, unused[3];
    uint8_t result, status, command;
    uint32_t data32;
    uint8_t bytes[32];
};
_Static_assert(sizeof(struct SMCMessage) == 80, "AppleSMC message size");

static int smcCall(io_connect_t smc, struct SMCMessage *m) {
    struct SMCMessage out = { 0 };
    size_t size = sizeof(out);
    if (IOConnectCallStructMethod(smc, 2, m, sizeof(*m), &out, &size) != kIOReturnSuccess || out.result) return -1;
    *m = out;
    return 0;
}

static double packageWatts(io_connect_t smc) {
    const uint32_t key = 'P' << 24 | 'C' << 16 | 'P' << 8 | 'R';
    struct SMCMessage m = { .key = key, .command = 9 };             // key information
    if (smcCall(smc, &m) || m.dataSize != 2) return -1;
    struct SMCMessage r = { .key = key, .command = 5, .dataSize = m.dataSize };
    if (smcCall(smc, &r)) return -1;
    return (double)(int16_t)(r.bytes[0] << 8 | r.bytes[1]) / 64.0;   // sp96
}

static int watts(double seconds) {
    io_service_t service = IOServiceGetMatchingService(0, IOServiceMatching("AppleSMC"));
    io_connect_t smc = 0;
    if (!service || IOServiceOpen(service, mach_task_self(), 0, &smc) != kIOReturnSuccess) {
        fprintf(stderr, "AppleSMC does not open\n");
        return 1;
    }
    double sum = 0, low = 1e9;
    int n = 0;
    // The kext refreshes the value twice a second.
    for (double t = 0; t < seconds; t += 0.5) {
        usleep(500000);
        const double w = packageWatts(smc);
        if (w <= 0) continue;
        sum += w;
        if (w < low) low = w;
        n++;
    }
    IOServiceClose(smc);
    IOObjectRelease(service);
    if (!n) { fprintf(stderr, "no package power in SMC key PCPR\n"); return 1; }
    printf("watts_average %.2f watts_lowest %.2f\n", sum / n, low);
    return 0;
}

int main(int argc, char **argv) {
    mach_timebase_info(&gTimebase);
    if (argc >= 3 && !strcmp(argv[1], "same")) return same(atoi(argv[2]));
    if (argc >= 4 && !strcmp(argv[1], "timer")) return realTime(atof(argv[2]), atoi(argv[3]), 0);
    if (argc >= 4 && !strcmp(argv[1], "signal")) return realTime(atof(argv[2]), atoi(argv[3]), 1);
    if (argc >= 3 && !strcmp(argv[1], "watts")) return watts(atof(argv[2]));
    fprintf(stderr, "usage: measure same <wakes> | timer <seconds> <busy> | signal <seconds> <busy> | watts <seconds>\n");
    return 2;
}
