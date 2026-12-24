// What the two optional rules (ccd_rank and ccd_rest) do to whole programs: an event simulation of a
// 5900XT around the real AMDCCDScheduler.cpp. Two psets of eight cores, threads that sleep and work, and
// the kernel reduced to what it does for them: choose_starting_pset, the CPU picker (idle hint, lowest
// idle core of the pset, of the other one, queue), active_thread and the decaying cpu_usage.
// Each case says what must not happen, or must, and prints what did. Run: tests/run.sh
//
// SCHED_SRC names another version of the source to compare with; -DCCD_031 is for 0.3.1 and before,
// which have neither rule: only the last case, where all versions must agree, is left then.
#include <algorithm>
#include <cmath>
#include <deque>
#include <functional>
#include <initializer_list>
#include <memory>
#include <queue>
#include <random>
#include <vector>
#include <stdlib.h>
static unsigned long long fakeTsc;
#define CCD_NOW() fakeTsc
#ifndef SCHED_SRC
#define SCHED_SRC "../AMDCCDScheduler.cpp"
#endif
#include SCHED_SRC

static int failures, checks;
#define CHECK(c) do { checks++; if (!(c)) { failures++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)

struct Obj { alignas(64) uint8_t b[0x700]; };
template <typename T> static void put(Obj &o, size_t off, T v) { memcpy(o.b + off, &v, sizeof v); }

// ---- The machine -----------------------------------------------------------------------------------
static constexpr uint32_t kFirst = 0x55555555;     // CPU 2n and 2n + 1 are one core
static constexpr size_t kProcessorPset = 0x28, kRunning = 0x10;
static Obj node, pset[2], cpu[32], kernelTask;
static void *processors[64];
static uint32_t idle;

static void showIdle() { for (auto &p : pset) put<uint64_t>(p, gL.psetIdleCpus, idle); }
static void *taskOf(void *thread) { return fld<void *>(thread, 0x630); }
static int thisCpu() { return 0; }
static int cpuOf(void *processor) { for (int c = 0; c < 32; c++) if (cpu[c].b == processor) return c; return -1; }

// xnu's own answer: the pset of the last processor, with that processor as the hint, or for a new thread
// the pset after the task's pset_hint.
static void *kernelAnswer(void *, void *thread, void **hint) {
    if (void *last = fld<void *>(thread, gL.threadLastProc)) { *hint = last; return fld<void *>(last, kProcessorPset); }
    return fld<void *>(taskOf(thread), gL.taskPsetHint) == pset[0].b ? pset[1].b : pset[0].b;
}

static uint64_t counted(uint64_t CpuCounters::*what) { return gCount[0].*what; }

static void machine(bool rank, int restMs) {
    for (Obj *o : {&node, &pset[0], &pset[1]}) memset(o->b, 0, sizeof o->b);
    memset(cpu, 0, sizeof cpu);
    memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed); memset(gCount, 0, sizeof gCount);
    put<uint64_t>(node, gL.nodePsetMap, 3);
    for (uint32_t p = 0; p < 2; p++) {
        const uint64_t all = 0xffffull << (16 * p);
        put<uint64_t>(pset[p], gL.psetPrimaryMap, kFirst & all);
        put<uint64_t>(pset[p], gL.psetRecommended, all);
        put<uint32_t>(pset[p], 0, p);
        put<int32_t>(pset[p], gL.psetOnlineCount, 16);
        gSeenPset[p] = pset[p].b;
    }
    for (uint32_t c = 0; c < 32; c++) { processors[c] = cpu[c].b; put<void *>(cpu[c], kProcessorPset, pset[c / 16].b); }
    idle = ~0u;
    showIdle();
    gOrg = kernelAnswer; gGetThreadTask = taskOf; gCpuNumber = thisCpu; gKernelTask = kernelTask.b;
    gState = 1; gPsets = 2; gMode = 1;
#ifndef CCD_031
    // What selector 21 gives on a 5900XT: the whole second CCD ranks behind the first.
    static const uint8_t ranks[32] = { 236, 236, 221, 221, 226, 226, 206, 206, 236, 236, 216, 216, 211, 211, 231, 231,
                                       201, 201, 176, 176, 166, 166, 186, 186, 191, 191, 171, 171, 181, 181, 196, 196 };
    for (uint32_t c = 0; c < 32; c++) { put<uint32_t>(cpu[c], gL.procCpuId, c); put<void *>(cpu[c], gL.procPrimary, cpu[c & ~1u].b); }
    gProcessorArray = processors; gTscHz = 3300000000ull;
    gRanked = 0; gRankOn = rank; setRest(restMs);
    takeRanking(ranks, 32);
#else
    (void)rank; (void)restMs;
#endif
}

#ifndef CCD_031
// 0.4.0's first version did not look at thread->cpu_usage and has no name for where it is.
template <typename L> static auto usageAt(const L &l, int) -> decltype(l.threadCpuUsage) { return l.threadCpuUsage; }
template <typename L> static size_t usageAt(const L &, long) { return 0x4fc; }

// ---- Threads at work ---------------------------------------------------------------------------------
struct Task { Obj object; };
struct Thread {
    Obj object;
    Task *task;
    int core = -1, last = -1;                  // the core it runs on, the one it ran on
    double onCcd[2] = {0, 0};                  // seconds
    int crossed = 0;                           // times it changed CCD
    double usage = 0, added = 0, seen = 0;     // thread->cpu_usage in seconds, what is not in it yet
    std::function<void(Thread &)> slept;       // what it does when it goes to sleep
};
struct Event {
    double at; uint64_t order; std::function<void()> run;
    bool operator<(const Event &other) const { return at > other.at || (at == other.at && order > other.order); }
};
static std::priority_queue<Event> events;
static std::deque<std::pair<Thread *, double>> queued;
static std::vector<std::unique_ptr<Task>> tasks;
static std::vector<std::unique_ptr<Thread>> threads;
static double now;
static uint64_t order;
static std::mt19937 generator;

static double between(double a, double b) { return a + (b - a) * (generator() / 4294967296.0); }
static double about(double mean) { return -mean * std::log1p(-(generator() / 4294967296.0)); }
static void in(double seconds, std::function<void()> what) { events.push({now + seconds, order++, std::move(what)}); }
static void runTo(double end) {
    while (!events.empty() && events.top().at <= end) {
        Event next = events.top();
        events.pop();
        now = next.at;
        next.run();
    }
    now = end;
}
static void begin(bool rank, int restMs) {
    events = {}; queued.clear(); threads.clear(); tasks.clear();
    now = 0; order = 0; generator.seed(7);
    machine(rank, restMs);
}

static Task *task(int ccd) {                   // xnu's own choice for it
    tasks.push_back(std::make_unique<Task>());
    memset(tasks.back()->object.b, 0, sizeof(Obj));
    put<void *>(tasks.back()->object, gL.taskPsetHint, pset[ccd].b);
    return tasks.back().get();
}
static Thread *thread(Task *of) {
    threads.push_back(std::make_unique<Thread>());
    Thread *t = threads.back().get();
    memset(t->object.b, 0, sizeof(Obj));
    put<int16_t>(t->object, kThreadSchedPri, 31);
    put<void *>(t->object, 0x630, of->object.b);
    t->task = of;
    return t;
}
// The CCD the process starts its threads on.
static int ccdOf(Task *t) {
    const uint64_t key = reinterpret_cast<uint64_t>(t->object.b) << 8;
    for (uint64_t v : gHome) if ((v & ~0xffull) == key) return v & 0x80 ? 0 : static_cast<int>(v & 0x7f) - 1;
    return -1;
}

// update_priority: every 125 ms the sum, and 5/8 of it stays.
static void account(Thread &t, bool ran) {
    constexpr double kTick = 0.125;
    for (double edge = (std::floor(t.seen / kTick) + 1) * kTick; edge <= now; edge += kTick) {
        if (ran) t.added += edge - t.seen;
        t.usage = (t.usage + t.added) * 5 / 8;
        t.added = 0;
        t.seen = edge;
    }
    if (ran) t.added += now - t.seen;
    t.seen = now;
}

static void run(Thread &t, double seconds, int core) {
    if (t.last >= 0 && t.last / 16 != core / 16) t.crossed++;
    t.core = t.last = core;
    put<void *>(t.object, gL.threadLastProc, cpu[core].b);
    put<void *>(t.task->object, gL.taskPsetHint, pset[core / 16].b);
    put<void *>(cpu[core], kRunning, static_cast<void *>(t.object.b));
    idle &= ~(3u << core);
    // The second thread of a core is not used here; it counts as busy with the first.
    put<void *>(cpu[core + 1], kRunning, static_cast<void *>(t.object.b));
    showIdle();
    t.onCcd[core / 16] += seconds;
    in(seconds, [&t, core] {
        account(t, true);
        t.core = -1;
        idle |= 3u << core;
        showIdle();
        if (!queued.empty()) {
            auto next = queued.front();
            queued.pop_front();
            account(*next.first, false);
            run(*next.first, next.second, core);
        }
        t.slept(t);
    });
}
static void wake(Thread &t, double seconds) {
    fakeTsc = (1ull << 40) + static_cast<unsigned long long>(now * 3.3e9);
    account(t, false);
    put<uint32_t>(t.object, usageAt(gL, 0), static_cast<uint32_t>(t.usage * 1e9));
    void *hint = nullptr;
    void *start = ccdChooseStartingPset(node.b, t.object.b, &hint);
    const int ccd = start == pset[0].b ? 0 : 1;
    int core = hint ? cpuOf(hint) & ~1 : -1;
    if (core >= 0 && (core / 16 != ccd || !(idle >> core & 1))) core = -1;
    for (int k = 0; core < 0 && k < 2; k++)
        if (uint32_t free = idle & kFirst & (0xffffu << (16 * (ccd ^ k)))) core = __builtin_ctz(free);
    if (core < 0) queued.push_back({&t, seconds});
    else run(t, seconds, core);
}
// Sleeps, works, and again.
static Thread *loop(Thread *t, std::function<double()> sleep, std::function<double()> work) {
    t->slept = [sleep, work](Thread &me) { in(sleep(), [&me, work] { wake(me, work()); }); };
    in(sleep(), [t, work] { wake(*t, work()); });
    return t;
}
static double shareOf(const Thread *t, int ccd) { return 100 * t->onCcd[ccd] / (t->onCcd[0] + t->onCcd[1]); }

// Short wakeups of forty daemons, about what an idle desktop does: some of them hit any moment on each CCD.
static void daemons() {
    for (int i = 0; i < 40; i++) loop(thread(task(i & 1)), [] { return about(0.1); }, [] { return about(0.0005); });
}
// A 60 Hz game: three threads that wake up together and work for three quarters of the frame.
static std::vector<Thread *> game(int ccd) {
    Task *t = task(ccd);
    std::vector<Thread *> all;
    for (int k = 0; k < 3; k++) all.push_back(loop(thread(t), [] { return 0.004; }, [] { return 0.0126; }));
    return all;
}
static Thread *lone(int ccd) { return loop(thread(task(ccd)), [] { return 0.001; }, [] { return between(0.002, 0.03); }); }

// ---- What must not happen ------------------------------------------------------------------------------
// Ordinary programs with a few threads that wake up on their own now and then have no thread at work.
static void drift() {
    begin(true, 1000);
    std::vector<Task *> all;
    for (int i = 0; i < 200; i++) {
        all.push_back(task(i & 1));
        for (int k = 0; k < 4; k++) loop(thread(all.back()), [] { return about(0.3); }, [] { return 0.0002; });
    }
    runTo(300);
    const auto first = std::count_if(all.begin(), all.end(), [](Task *t) { return ccdOf(t) == 0; });
    printf("drift: %ld of 200 processes with four light threads start on CCD 0 after 300 s (100 at first)\n", static_cast<long>(first));
    CHECK(first == 100 && counted(&CpuCounters::better) == 0 && counted(&CpuCounters::rested) == 0);
}
// Nor do daemons of a single thread, however often they wake up.
static void lightThreads() {
    begin(true, 1000);
    std::vector<Task *> all;
    for (int i = 0; i < 40; i++) {
        all.push_back(task(i & 1));
        loop(thread(all.back()), [] { return between(0.01, 0.05); }, [] { return 0.0001; });
    }
    runTo(300);
    const auto first = std::count_if(all.begin(), all.end(), [](Task *t) { return ccdOf(t) == 0; });
    printf("light threads: %ld of 40 single-thread daemons start on CCD 0 after 300 s (20 at first)\n", static_cast<long>(first));
    CHECK(first == 20 && counted(&CpuCounters::better) == 0);
}
static void besideAGame() {
    begin(true, 1000);
    const auto frames = game(0);
    Thread *busy = lone(1);
    runTo(300);
    printf("beside a game on CCD 0: a busy process of one thread spends %.1f%% of its time there\n", shareOf(busy, 0));
    CHECK(shareOf(busy, 0) < 1 && shareOf(frames[0], 1) < 1);
    // The other way round there is room, and both gain.
    begin(true, 1000);
    game(1);
    busy = lone(1);
    runTo(60);
    CHECK(shareOf(busy, 0) > 90);
}
static void compileJobs() {
    double onFirst[2];
    for (bool on : {false, true}) {
        begin(on, on ? 1000 : 0);
        std::vector<Thread *> jobs;
        for (int i = 0; i < 8; i++)
            jobs.push_back(loop(thread(task(i & 1)), [] { return between(0.0002, 0.002); }, [] { return between(0.005, 0.06); }));
        runTo(60);
        double all = 0, first = 0;
        for (const Thread *t : jobs) { first += t->onCcd[0]; all += t->onCcd[0] + t->onCcd[1]; }
        onFirst[on] = 8 * first / all;
    }
    printf("eight compile jobs of one thread: %.2f of them on CCD 0, %.2f with the rules off\n", onFirst[1], onFirst[0]);
    CHECK(std::fabs(onFirst[1] - onFirst[0]) < 0.2);
}
// A pool that computes in long slices looks like a process at rest between two wakeups.
static void computePool(int size, double slice) {
    double split[2];
    int moved = 0;
    for (bool on : {false, true}) {
        begin(on, on ? 1000 : 0);
        Task *pool = task(0);
        std::vector<Thread *> all;
        for (int k = 0; k < size; k++)
            all.push_back(loop(thread(pool), [] { return 0.001; }, [slice] { return between(0.5 * slice, 1.5 * slice); }));
        const double step = 0.05, end = 600;
        double both = 0;
        for (double t = step; t <= end; t += step) {
            runTo(t);
            bool there[2] = {false, false};
            for (const Thread *w : all) if (w->core >= 0) there[w->core / 16] = true;
            if (there[0] && there[1]) both += step;
        }
        split[on] = 100 * both / end;
        if (on) moved = static_cast<int>(counted(&CpuCounters::better) + counted(&CpuCounters::rested));
    }
    printf("a pool of %d threads in slices of %g s: on both CCDs %.1f%% of the time, %.1f%% with the rules off, moved %d times\n",
           size, slice, split[1], split[0], moved);
    CHECK(split[1] <= split[0] + 0.5 && moved == 0);
}
// One thread wakes up all the time and the others of its process never do, because they never sleep.
static void quietColleagues() {
    begin(true, 1000);
    Task *app = task(1);
    for (int k = 0; k < 2; k++) loop(thread(app), [] { return 0.001; }, [] { return 1000.0; });
    Thread *front = loop(thread(app), [] { return 0.002; }, [] { return between(0.005, 0.03); });
    runTo(120);
    printf("one of three threads at work wakes up: %.1f%% of its time away from the other two\n", shareOf(front, 0));
    CHECK(shareOf(front, 0) == 0 && counted(&CpuCounters::better) == 0);
}
// A placement that read the clock just before the tick another CPU has already stored.
static void lateTick() {
    begin(true, 1000);
    Task *app = task(0);
    Thread *one = thread(app), *two = thread(app), *three = thread(app);
    idle = 0xffff0000u | 0xf;                  // two cores of CCD 0 are idle, all of CCD 1
    showIdle();
    // Those that work there are somebody else's, and known.
    Thread *others = thread(task(0));
    for (int c = 4; c < 16; c++) put<void *>(cpu[c], kRunning, static_cast<void *>(others->object.b));
    const auto place = [](Thread *t, unsigned long long tsc) {
        fakeTsc = tsc;
        void *hint = nullptr;
        return ccdChooseStartingPset(node.b, t->object.b, &hint);
    };
    const unsigned long long edge = 1000ull << 28;
    place(others, edge - 6000);
    place(one, edge - 5000);
    place(two, edge + 10);
    void *start = place(three, edge - 10);
    printf("a clock read 20 counts before another's: %llu rests, starts on CCD %d\n",
           static_cast<unsigned long long>(counted(&CpuCounters::rested)), start == pset[1].b);
    CHECK(counted(&CpuCounters::rested) == 0 && start == pset[0].b);
}

// ---- What the rules are for ----------------------------------------------------------------------------
// One thread at work on a Mac that otherwise only ticks over: it gets the better CCD within seconds,
// gives it back when it rests, and again when a game starts there.
static void loneWorker() {
    begin(true, 0);
    daemons();
    Thread *busy = lone(1);
    runTo(10);
    const double after = busy->onCcd[1];
    runTo(60);
    printf("one thread at work beside forty daemons: %.1f s before it got the better CCD, then %.1f%% of its time there\n",
           after, 100 * (busy->onCcd[0]) / (busy->onCcd[0] + busy->onCcd[1] - after));
    CHECK(ccdOf(busy->task) == 0 && after < 10 && busy->onCcd[1] < after + 1);
    CHECK(counted(&CpuCounters::better) >= 1);

    begin(true, 0);
    bool awake = true;
    busy = thread(task(1));
    loop(busy, [&awake] { return awake ? 0.001 : 1.5; }, [&awake] { return awake ? 0.01 : 0.0001; });
    runTo(5);
    CHECK(ccdOf(busy->task) == 0);
    awake = false;
    runTo(12);
    CHECK(ccdOf(busy->task) == 1);

    begin(true, 0);
    busy = lone(1);
    runTo(5);
    CHECK(ccdOf(busy->task) == 0);
    game(0);
    runTo(65);
    const double shared = busy->onCcd[0];
    runTo(120);
    printf("a game starts on the CCD on loan: back home after %.1f s of work\n", shared - 5);
    CHECK(ccdOf(busy->task) == 1 && busy->onCcd[0] == shared && shared < 45);
}
// A process at rest on a CCD that others fill moves away, once, and stays together.
static void awayFromTheCrowd() {
    begin(false, 1000);
    Task *app = task(0);
    std::vector<Thread *> own;
    for (int k = 0; k < 3; k++) own.push_back(loop(thread(app), [] { return 5.0; }, [] { return 0.01; }));
    Task *crowd = task(0);
    for (int k = 0; k < 6; k++) loop(thread(crowd), [] { return 0.001; }, [] { return 100.0; });
    runTo(7);
    CHECK(ccdOf(app) == 0);
    runTo(60);
    printf("a process at rest beside six busy threads of another: home CCD %d, moved %llu times\n", ccdOf(app),
           static_cast<unsigned long long>(counted(&CpuCounters::rested)));
    CHECK(ccdOf(app) == 1 && ccdOf(crowd) == 0 && counted(&CpuCounters::rested) == 1);
    for (const Thread *t : own) CHECK(t->crossed <= 1);
}
#endif

// ---- Both rules off ----------------------------------------------------------------------------------
// The answers of 0.3.1 to two million placements, as one number: made with -DCCD_031 and the source of
// AMDCCDScheduler 0.3.1 as SCHED_SRC.
static constexpr uint64_t kAnswersOf031 = 0x1ac10350333153ef;

static void asBefore() {
    machine(false, 0);
    static Obj app[500], waking;
    uint64_t state = 88172645463325252ull, sum = 14695981039346656037ull;
    const auto random = [&state] { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state; };
    const auto add = [&sum](uint64_t v) { sum = (sum ^ v) * 1099511628211ull; };
    for (auto &a : app) { memset(a.b, 0, sizeof a.b); put<void *>(a, gL.taskPsetHint, pset[random() & 1].b); }
    fakeTsc = 1ull << 40;
    for (int n = 0; n < 2000000; n++) {
        const uint64_t r = random();
        fakeTsc += r >> 40;                    // up to 5 ms
        if ((r & 7) == 0) idle = static_cast<uint32_t>(random() | random());
        if ((r & 0x3ff) == 0) idle &= r & 0x400 ? 0xffff : 0xffff0000;    // a full CCD
        showIdle();
        Obj &a = app[(r >> 8) % 500];
        put<void *>(waking, 0x630, r % 97 == 0 ? kernelTask.b : a.b);
        put<int16_t>(waking, kThreadSchedPri, r % 89 == 0 ? 97 : 31);
        put<void *>(waking, gL.threadAffinitySet, r % 83 == 0 ? pset[0].b : nullptr);
        put<void *>(waking, gL.threadLastProc, r % 5 == 0 ? nullptr : cpu[(r >> 20) & 31].b);
        void *hint = nullptr;
        void *start = ccdChooseStartingPset(node.b, waking.b, &hint);
        add(start == pset[1].b);
        add(static_cast<uint64_t>(cpuOf(hint) + 1));
        put<void *>(a, gL.taskPsetHint, start);
    }
    for (auto what : {&CpuCounters::placed, &CpuCounters::kept, &CpuCounters::same, &CpuCounters::homes, &CpuCounters::full}) add(counted(what));
    printf("both rules off, two million placements: %016llx\n", static_cast<unsigned long long>(sum));
    CHECK(sum == kAnswersOf031);
}

int main() {
#ifndef CCD_031
    drift();
    lightThreads();
    besideAGame();
    compileJobs();
    computePool(6, 8);
    computePool(8, 8);
    computePool(4, 2);
    quietColleagues();
    lateTick();
    loneWorker();
    awayFromTheCrowd();
#endif
    asBefore();
    printf("%s (%d checks, %d failed)\n", failures ? "TESTS FAILED" : "TESTS OK", checks, failures);
    return failures != 0;
}
