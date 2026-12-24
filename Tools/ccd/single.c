// One thread at work, as most of a program's life is: 10 ms of arithmetic, a short wait, and again.
//
//   single <pieces> [<pieces before>]
//
// prints the milliseconds the work took, and the CPUs it ran on by share. The pieces before are the same
// work and do not count: they give the scheduler time to see what kind of process this is.
//
// Build: clang -O2 single.c -o single

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static size_t cpuNow(void) {
    size_t cpu = 0;
    pthread_cpu_number_np(&cpu);
    return cpu;
}

int main(int argc, char **argv) {
    const int pieces = argc > 1 ? atoi(argv[1]) : 100, before = argc > 2 ? atoi(argv[2]) : 0;
    if (pieces < 1 || before < 0) return 2;
    static unsigned share[256];
    uint64_t x = 88172645463325252ull, spent = 0;
    for (int i = -before; i < pieces; i++) {
        const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int k = 0; k < 8000000; k++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; }
        const uint64_t took = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        const size_t cpu = cpuNow();
        if (i >= 0) {
            spent += took;
            if (cpu < 256) share[cpu]++;
        }
        usleep(300);
    }
    printf("ms %.1f cpus", (double)spent / 1e6);
    for (int best = 0; best >= 0;) {
        best = -1;
        for (int c = 0; c < 256; c++) if (share[c] && (best < 0 || share[c] > share[best])) best = c;
        if (best >= 0) { printf(" %d:%u%%", best, 100 * share[best] / (unsigned)pieces); share[best] = 0; }
    }
    printf("%s\n", x ? "" : " ");
    return 0;
}
