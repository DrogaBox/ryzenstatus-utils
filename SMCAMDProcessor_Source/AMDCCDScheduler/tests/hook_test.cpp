// Exercises the real AMDCCDScheduler.cpp hook logic against fake kernel objects, once per kernel
// layout the kext knows (offsets from its kLayouts table). Run: tests/run.sh
#include <initializer_list>
#include <vector>
#include <thread>
#include <atomic>
static std::atomic<unsigned long long> fakeTsc;
#define CCD_NOW() fakeTsc
#include "../AMDCCDScheduler.cpp"
#include <stdlib.h>

static int failures, checks;
#define CHECK(c) do { checks++; if (!(c)) { failures++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)

struct Obj { alignas(16) uint8_t b[0x700]; };
template <typename T> static void put(Obj &o, size_t off, T v) { memcpy(o.b + off, &v, sizeof v); }

static Obj node, pset0, pset1, procOnP0;

static Obj kernelTaskObj;
static thread_local int fakeCpu;
static void *orgReturn;      // what the fake original returns
static void *orgHint;        // processor hint the fake original writes (if non-null)
static std::atomic<int> orgCalls;

static void *fakeOrg(void *, void *, void **hint) {
    orgCalls++;
    if (orgHint && hint) *hint = orgHint;
    return orgReturn;
}
static void *fakeGetThreadTask(void *thread) { void *t; memcpy(&t, (uint8_t *)thread + 0x630, sizeof t); return t; }
static int fakeCpuNumber() { return fakeCpu; }

static void makeThread(Obj &th, Obj &task, int16_t pri = 31, void *aset = nullptr, void *lastProc = nullptr) {
    memset(th.b, 0, sizeof th.b);
    put<void *>(th, gL.threadAffinitySet, aset);
    put<void *>(th, gL.threadLastProc, lastProc);
    put<int16_t>(th, 0x434, pri);
    put<void *>(th, 0x630, task.b);
}
static void makeTask(Obj &task, void *hint) { memset(task.b, 0, sizeof task.b); put<void *>(task, gL.taskPsetHint, hint); }
static uint64_t stat(const char *name) {
    struct sysctl_req r = { nullptr };
    ccdStatSysctl(nullptr, nullptr, 0, &r);
    const char *p = strstr(g_test_str_out, name);
    return p ? strtoull(p + strlen(name) + 1, nullptr, 10) : ~0ULL;
}
static void resetCounters() { memset(gCount, 0, sizeof gCount); }

static void runSuite() {
    for (Obj *o : {&node, &pset0, &pset1, &procOnP0}) memset(o->b, 0, sizeof o->b);
    memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed); memset(gSeenPset, 0, sizeof gSeenPset);
    resetCounters();
    put<uint64_t>(node, gL.nodePsetMap, 0x3);
    // Both psets: CPUs 0-7, primaries 0-3 (4-7 are their SMT siblings), all recommended, all idle.
    for (Obj *ps : {&pset0, &pset1}) { put<uint64_t>(*ps, gL.psetRecommended, 0xff); put<uint64_t>(*ps, gL.psetIdleCpus, 0xff); put<uint64_t>(*ps, gL.psetPrimaryMap, 0x0f); }
    put<uint32_t>(pset0, 0, 0); put<int32_t>(pset0, gL.psetOnlineCount, 12);
    put<uint32_t>(pset1, 0, 1); put<int32_t>(pset1, gL.psetOnlineCount, 12);
    put<void *>(procOnP0, 0x28, pset0.b);
    gOrg = fakeOrg; gGetThreadTask = fakeGetThreadTask; gCpuNumber = fakeCpuNumber;
    gKernelTask = kernelTaskObj.b; gState = 1; gPsets = 2; gMode = 1;

    Obj taskA, th1, th2;
    void *hint;

    // 1. First placement of a process: home = its pset_hint (xnu's own pick, here pset1); the kernel
    //    wanted pset0, the hook starts it in pset1 and clears the hint.
    makeTask(taskA, pset1.b); makeThread(th1, taskA);
    orgReturn = pset0.b; orgHint = nullptr; hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th1.b, &hint) == pset1.b);
    CHECK(hint == nullptr);
    CHECK(stat("new") == 1 && stat("kept") == 1 && stat("nohint") == 1 && stat("same") == 0);

    // 2. pset_hint drifts to pset0 (thread_setrun rewrote it); a thread that last ran on pset0 comes
    //    back: the home stays pset1 and the stale hint processor (on pset0) is dropped.
    put<void *>(taskA, gL.taskPsetHint, pset0.b);
    makeThread(th2, taskA, 31, nullptr, procOnP0.b);
    orgReturn = pset0.b; orgHint = procOnP0.b; hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th2.b, &hint) == pset1.b);
    CHECK(hint == nullptr);
    CHECK(stat("nohint") == 1);  // no second home for the same task

    // 3. The kernel already picked the home pset: its result and its hint are kept.
    orgReturn = pset1.b; orgHint = procOnP0.b; hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th2.b, &hint) == pset1.b);
    CHECK(hint == procOnP0.b);
    CHECK(stat("same") == 1);

    // 3b. Home pset (pset1) has only idle SMT siblings (CPUs 4-7), no idle primary core: the kernel's
    //     choice and its hint stand and the placement counts as full. An idle primary that is not
    //     recommended does not count either. Once a recommended primary is idle, the thread goes home.
    put<uint64_t>(pset1, gL.psetIdleCpus, 0xf0);
    orgReturn = pset0.b; orgHint = procOnP0.b; hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th2.b, &hint) == pset0.b);
    CHECK(hint == procOnP0.b);
    CHECK(stat("full") == 1 && stat("kept") == 2);
    put<uint64_t>(pset1, gL.psetIdleCpus, 0xf4); put<uint64_t>(pset1, gL.psetRecommended, 0xfb);  // CPU 2 idle but not recommended
    CHECK(ccdChooseStartingPset(node.b, th2.b, &hint) == pset0.b);
    CHECK(stat("full") == 2);
    put<uint64_t>(pset1, gL.psetRecommended, 0xff);
    hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th2.b, &hint) == pset1.b);
    CHECK(hint == nullptr && stat("kept") == 3);
    put<uint64_t>(pset1, gL.psetIdleCpus, 0xff);
    orgHint = nullptr;

    // 4. Realtime, affinity-set and kernel_task threads go to the original untouched and uncounted.
    uint64_t placed = stat("new");
    Obj rt; makeThread(rt, taskA, 97);
    orgReturn = pset0.b; orgHint = nullptr; hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, rt.b, &hint) == pset0.b);
    Obj as; makeThread(as, taskA, 31, (void *)0x1234);
    CHECK(ccdChooseStartingPset(node.b, as.b, &hint) == pset0.b);
    Obj kth; makeThread(kth, kernelTaskObj);
    CHECK(ccdChooseStartingPset(node.b, kth.b, &hint) == pset0.b);
    CHECK(stat("new") == placed);

    // 5. Home pset offline or outside the node: the kernel's choice stands.
    put<int32_t>(pset1, gL.psetOnlineCount, 0);
    orgReturn = pset0.b; hint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th1.b, &hint) == pset0.b);
    put<int32_t>(pset1, gL.psetOnlineCount, 12);
    put<uint64_t>(node, gL.nodePsetMap, 0x1);
    CHECK(ccdChooseStartingPset(node.b, th1.b, &hint) == pset0.b);
    put<uint64_t>(node, gL.nodePsetMap, 0x3);

    // 6. Mode 0: original only, nothing counted.
    resetCounters(); gMode = 0;
    orgReturn = pset0.b;
    CHECK(ccdChooseStartingPset(node.b, th1.b, &hint) == pset0.b);
    CHECK(stat("new") == 0);

    // 7. Mode 2 (0.1.0): only first placements move, towards the current pset_hint.
    gMode = 2;
    Obj taskB, fresh, ran; makeTask(taskB, pset1.b); makeThread(fresh, taskB); makeThread(ran, taskB, 31, nullptr, procOnP0.b);
    orgReturn = pset0.b; orgHint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, fresh.b, &hint) == pset1.b);
    CHECK(ccdChooseStartingPset(node.b, ran.b, &hint) == pset0.b);
    CHECK(stat("kept") == 1);

    // 8. Counters are per CPU and summed by the sysctl.
    resetCounters(); gMode = 1;
    for (int c = 0; c < 24; c++) { fakeCpu = c; orgReturn = pset1.b; ccdChooseStartingPset(node.b, th1.b, &hint); }
    fakeCpu = 999;  // out of range lands in slot 0
    ccdChooseStartingPset(node.b, th1.b, &hint);
    CHECK(stat("new") == 25 && stat("same") == 25);
    fakeCpu = 0;

    // 9. Churn: 1000 long-lived processes keep running (a placement every second) while 40000
    //    short-lived ones start, run once and die (a build). Live processes must keep their home.
    std::vector<Obj> *live = new std::vector<Obj>(1000), *dead = new std::vector<Obj>(400);
    Obj t; int wrongHome = 0;
    for (size_t i = 0; i < live->size(); i++) {
        makeTask((*live)[i], (i & 1) ? pset1.b : pset0.b);
        makeThread(t, (*live)[i]); orgReturn = pset0.b; ccdChooseStartingPset(node.b, t.b, &hint);
        put<void *>((*live)[i], gL.taskPsetHint, pset0.b);  // pset_hint drifts afterwards
    }
    for (int k = 0; k < 40000; k++) {
        Obj &d = (*dead)[k % dead->size()];  // addresses get reused, as zone memory does
        makeTask(d, (k & 1) ? pset1.b : pset0.b);
        makeThread(t, d); orgReturn = pset0.b; ccdChooseStartingPset(node.b, t.b, &hint);
        if (k % 50 == 49) {
            fakeTsc += 1ULL << 32;  // next second
            for (size_t i = 0; i < live->size(); i++) {
                makeThread(t, (*live)[i], 31, nullptr, procOnP0.b); orgReturn = pset0.b;
                if (ccdChooseStartingPset(node.b, t.b, &hint) != ((i & 1) ? pset1.b : pset0.b)) wrongHome++;
            }
        }
    }
    printf("live-process placements that lost their home during 40000 short processes: %d of %zu\n", wrongHome, (size_t)800 * 1000);
    CHECK(wrongHome == 0);
    // And with far more distinct dead processes than slots, each a new address:
    std::vector<Obj> *many = new std::vector<Obj>(50000);
    wrongHome = 0;
    for (size_t k = 0; k < many->size(); k++) {
        makeTask((*many)[k], pset0.b); makeThread(t, (*many)[k]); orgReturn = pset0.b; ccdChooseStartingPset(node.b, t.b, &hint);
        if (k % 50 == 49) {
            fakeTsc += 1ULL << 32;
            for (size_t i = 0; i < live->size(); i++) {
                makeThread(t, (*live)[i], 31, nullptr, procOnP0.b); orgReturn = pset0.b;
                if (ccdChooseStartingPset(node.b, t.b, &hint) != ((i & 1) ? pset1.b : pset0.b)) wrongHome++;
            }
        }
    }
    printf("same with 50000 distinct short processes (3x the table): %d of %zu\n", wrongHome, (size_t)1000 * 1000);
    CHECK(wrongHome < 1000);  // under 0.1%
    // 9b. Every place of a process taken, and a CPU that read the clock just before the tick another one has
    //     already stored for a process that is awake: that one is the newest there, not the oldest.
    {
        memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed);
        const auto place = [](uint64_t at) { return (at >> 4) * 0x9E3779B97F4A7C15ULL >> 50; };
        uint64_t same[kProbe + 1], at = 1ull << 44;          // the addresses are never read
        size_t n = 0;
        for (same[n++] = at; n < arrsize(same);) if (place(at += 2048) == place(same[0])) same[n++] = at;
        const unsigned long long edge = 7000ull << kTickShift;
        const auto home = [&](size_t i, unsigned long long tsc) { fakeTsc = tsc; return homeFor(reinterpret_cast<void *>(same[i]), 0, 1); };
        for (size_t i = 0; i + 1 < kProbe; i++) CHECK(home(i, edge - 5000).assigned);
        CHECK(home(kProbe - 1, edge + 10).assigned);
        CHECK(home(kProbe, edge - 10).assigned);
        CHECK(!home(kProbe - 1, edge + 20).assigned);
        memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed);
    }
    // 10. Mode sysctl accepts 0..2 only.
    struct sysctl_req w = { (void *)1 };
    g_test_int_in = 3; CHECK(ccdModeSysctl(nullptr, nullptr, 0, &w) == EINVAL && gMode == 1);
    g_test_int_in = 2; CHECK(ccdModeSysctl(nullptr, nullptr, 0, &w) == 0 && gMode == 2);
    g_test_int_in = 0; CHECK(ccdModeSysctl(nullptr, nullptr, 0, &w) == 0 && gMode == 0);

    // 11. Concurrency: 16 threads place threads of the same 64 new processes at once; every
    //     process must end up with one home that all of them see.
    gMode = 1; memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed);
    static Obj ctasks[64];
    for (int i = 0; i < 64; i++) makeTask(ctasks[i], (i & 1) ? pset1.b : pset0.b);
    static std::atomic<void *> seen[64];
    for (auto &x : seen) x.store(nullptr);
    std::atomic<int> mismatch{0};
    std::vector<std::thread> ts;
    for (int w = 0; w < 16; w++) ts.emplace_back([w, &mismatch] {
        fakeCpu = w;
        Obj th; void *h;
        for (int n = 0; n < 20000; n++) {
            int i = (n * 7 + w) & 63;
            makeThread(th, ctasks[i]);
            void *r = ccdChooseStartingPset(node.b, th.b, &h);
            void *expect = nullptr;
            if (!seen[i].compare_exchange_strong(expect, r) && expect != r) mismatch++;
        }
    });
    for (auto &x : ts) x.join();
    CHECK(mismatch.load() == 0);
    printf("concurrent placements with a different home for the same process: %d\n", mismatch.load());
}

// The install path: ccdInstall on a fake prologue built from each layout's own tables, with every
// symbol solved from a table. The route outcome decides between state 1 and 4: a route that reports
// done with the original written and no error installs; a refused route, a route that left the
// original null, or one that leaves an error behind (a patch that did not land, guarded since
// b4b3caaf) all do not.
static void installPath() {
    printf("-- install path\n");
    for (size_t i = 0; i < arrsize(kLayouts); i++) {
        const Layout &L = kLayouts[i];
        static uint8_t fn[0x400], picker[0x800];
        memset(fn, 0xcc, sizeof fn); memset(picker, 0xcc, sizeof picker);
        for (size_t k = 0; k < L.headLen; k++) if (L.head[k] <= 0xff) fn[k] = static_cast<uint8_t>(L.head[k]);
        for (size_t k = 0; k < L.moreLen; k++) memcpy(fn + L.more[k].off, L.more[k].bytes, L.more[k].len);
        memcpy(picker + L.pickerOff, L.pick, L.pickLen);
        for (size_t k = 0; k < L.hintLen; k++) memcpy(picker + L.hint[k].off, L.hint[k].bytes, L.hint[k].len);
        const mach_vm_address_t f = reinterpret_cast<mach_vm_address_t>(fn), gtt = f + 0x3f0;
        int32_t rel = static_cast<int32_t>(gtt - (f + L.callOff + 5));
        memcpy(fn + L.callOff + 1, &rel, sizeof rel);
        const mach_vm_address_t pk = reinterpret_cast<mach_vm_address_t>(picker);
        static void *kernelTask = kernelTaskObj.b;
        static uint32_t numPsets = 2;
        static uint64_t tscFreq = 3800000000ull;
        static Obj cpuObj;
        static uint8_t work[2][0x200];
        memset(work, 0xcc, sizeof work);
        CHECK(L.workLen == arrsize(work));
        for (size_t k = 0; k < L.workLen; k++) memcpy(work[k] + L.work[k].at.off, L.work[k].at.bytes, L.work[k].at.len);
        KernelPatcher::Solved table[] = {
            {"_choose_starting_pset", f},
            {"_get_threadtask", gtt},
            {"_kernel_task", reinterpret_cast<mach_vm_address_t>(&kernelTask)},
            {"_cpu_number", reinterpret_cast<mach_vm_address_t>(cpuObj.b)},
            {"_sched_num_psets", reinterpret_cast<mach_vm_address_t>(&numPsets)},
            {"_tscFreq", reinterpret_cast<mach_vm_address_t>(&tscFreq)},
            {L.picker, pk},
            {L.work[0].function, reinterpret_cast<mach_vm_address_t>(work[0])},
            {L.work[1].function, reinterpret_cast<mach_vm_address_t>(work[1])},
        };
        KernelPatcher::solveTable = table;
        KernelPatcher::solveCount = arrsize(table);
        KernelPatcher patcher;

        // Route done, original written, no error: installed.
        gOrg = nullptr;
        KernelPatcher::routeResult = true; KernelPatcher::routeWritesOrg = true;
        KernelPatcher::routeError = KernelPatcher::Error::NoError;
        ccdInstall(patcher);
        CHECK(gState == 1 && gOrg != nullptr);
        CHECK(gL.name == L.name && gPsets == 2);
        // Both rules are off, and can be switched on.
        CHECK(gTscHz == tscFreq && gRankOn == 0 && gRestMs == 0 && gRestTicks == 0 && gCanTell && gLoanRestTicks == 16);
        struct sysctl_req w = { (void *)1 };
        g_test_int_in = 1;    CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0 && gRankOn == 1);
        g_test_int_in = 1000; CHECK(ccdRestSysctl(nullptr, nullptr, 0, &w) == 0 && gRestTicks == 16);
        // On from the start with their boot-args; a value that makes no sense is no wish.
        const auto boot = [&](int rank, int rest) {
            gOrg = nullptr; gRankOn = 0; setRest(0);
            g_test_boot_args[0] = {"ccdrank", rank}; g_test_boot_args[1] = {"ccdrest", rest};
            ccdInstall(patcher);
            g_test_boot_args[0] = g_test_boot_args[1] = {};
        };
        boot(1, 250);  CHECK(gState == 1 && gRankOn == 1 && gRestMs == 250 && gRestTicks == 5);
        boot(2, 50);   CHECK(gState == 1 && gRankOn == 0 && gRestMs == 0 && gRestTicks == 0);
        // A kernel that keeps cpu_usage or active_thread elsewhere: the hook as always, without the rules.
        for (size_t k = 0; k < L.workLen; k++) {
            uint8_t &last = work[k][L.work[k].at.off + L.work[k].at.len - 1];
            last ^= 1;
            boot(1, 1000);
            CHECK(gState == 1 && gOrg != nullptr && !gCanTell && gRankOn == 0 && gRestMs == 0 && gRestTicks == 0);
            g_test_int_in = 1;    CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == ENOTSUP && gRankOn == 0);
            g_test_int_in = 1000; CHECK(ccdRestSysctl(nullptr, nullptr, 0, &w) == ENOTSUP && gRestTicks == 0);
            g_test_int_in = 0;    CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0 && ccdRestSysctl(nullptr, nullptr, 0, &w) == 0);
            last ^= 1;
        }
        const char *function = table[arrsize(table) - 1].name;
        table[arrsize(table) - 1].name = "_gone";
        boot(1, 1000); CHECK(gState == 1 && !gCanTell && gRankOn == 0);
        table[arrsize(table) - 1].name = function;
        boot(0, 0);    CHECK(gState == 1 && gCanTell && gRankOn == 0 && gRestTicks == 0);
        CHECK(IOService::handler != nullptr && !strcmp(IOService::key, "AMDRyzenCoreRanking") && IOService::matching.references == 0);

        // Route refused (the error is what a failed patch leaves): not installed.
        gOrg = nullptr;
        KernelPatcher::routeResult = false;
        KernelPatcher::routeError = KernelPatcher::Error::MemoryIssue;
        ccdInstall(patcher);
        CHECK(gState == 4);

        // Route reported done but the original was never written: not installed.
        gOrg = nullptr;
        KernelPatcher::routeResult = true; KernelPatcher::routeWritesOrg = false;
        KernelPatcher::routeError = KernelPatcher::Error::NoError;
        ccdInstall(patcher);
        CHECK(gState == 4 && gOrg == nullptr);

        // Route done, original written, but an error is left behind: not installed.
        KernelPatcher::routeWritesOrg = true;
        KernelPatcher::routeError = KernelPatcher::Error::MemoryIssue;
        ccdInstall(patcher);
        CHECK(gState == 4 && gOrg != nullptr);
        KernelPatcher::solveTable = nullptr; KernelPatcher::solveCount = 0;
        KernelPatcher::routeResult = false; KernelPatcher::routeWritesOrg = false;
        KernelPatcher::routeError = KernelPatcher::Error::NoError;
    }
}

// Each layout's byte checks, run on a buffer built from that layout's own tables: it must match its
// own bytes, reject the other layouts', reject a changed byte and reject a call that is not to
// get_threadtask. Catches overlapping or out-of-order entries in the tables.
static void layoutTables() {
    for (size_t i = 0; i < arrsize(kLayouts); i++) {
        const Layout &L = kLayouts[i];
        static uint8_t fn[0x400], picker[0x800];
        memset(fn, 0xcc, sizeof fn); memset(picker, 0xcc, sizeof picker);
        for (size_t k = 0; k < L.headLen; k++) if (L.head[k] <= 0xff) fn[k] = static_cast<uint8_t>(L.head[k]);
        for (size_t k = 0; k < L.moreLen; k++) {
            CHECK(L.more[k].off >= L.headLen && L.more[k].off + L.more[k].len <= sizeof fn);
            memcpy(fn + L.more[k].off, L.more[k].bytes, L.more[k].len);
        }
        memcpy(picker + L.pickerOff, L.pick, L.pickLen);
        for (size_t k = 0; k < L.hintLen; k++) memcpy(picker + L.hint[k].off, L.hint[k].bytes, L.hint[k].len);
        const mach_vm_address_t f = reinterpret_cast<mach_vm_address_t>(fn), gtt = f + 0x3f0;
        int32_t rel = static_cast<int32_t>(gtt - (f + L.callOff + 5));
        CHECK(fn[L.callOff] == 0xe8);
        memcpy(fn + L.callOff + 1, &rel, sizeof rel);
        const mach_vm_address_t pk = reinterpret_cast<mach_vm_address_t>(picker);
        char why[96];
        CHECK(layoutMatches(L, f, gtt, pk, why, sizeof why));
        for (size_t j = 0; j < arrsize(kLayouts); j++)
            if (j != i) CHECK(!layoutMatches(kLayouts[j], f, gtt, pk, why, sizeof why));
        CHECK(!layoutMatches(L, f, gtt + 1, pk, why, sizeof why) && strstr(why, "get_threadtask"));
        CHECK(!layoutMatches(L, f, gtt, 0, why, sizeof why));
        uint8_t &last = fn[L.more[L.moreLen - 1].off + L.more[L.moreLen - 1].len - 1];
        last ^= 1;
        CHECK(!layoutMatches(L, f, gtt, pk, why, sizeof why));
        last ^= 1;
        picker[L.pickerOff] ^= 1;
        CHECK(!layoutMatches(L, f, gtt, pk, why, sizeof why));
        picker[L.pickerOff] ^= 1;
        for (size_t k = 0; k < L.hintLen; k++) {
            picker[L.hint[k].off + L.hint[k].len - 1] ^= 1;
            CHECK(!layoutMatches(L, f, gtt, pk, why, sizeof why));
            picker[L.hint[k].off + L.hint[k].len - 1] ^= 1;
        }
        CHECK(layoutMatches(L, f, gtt, pk, why, sizeof why));
    }
}

// ---- A 5900XT: two psets of eight cores, CPU 2n and 2n + 1 are one core ------------------------------
struct Machine {
    Obj cpu[34], pset[2];
    Obj stranger, strangers, idler;     // a thread of another process, which every busy CPU runs, and an idle thread
    void *array[64];
    uint64_t idle;

    Machine() {
        memset(this, 0, sizeof *this);
        memset(node.b, 0, sizeof node.b);
        put<uint64_t>(node, gL.nodePsetMap, 0x3);
        for (uint32_t p = 0; p < 2; p++) {
            const uint64_t all = 0xffffull << (16 * p);
            put<uint64_t>(pset[p], gL.psetPrimaryMap, 0x55555555ull & all);
            put<uint64_t>(pset[p], gL.psetRecommended, all);
            put<uint32_t>(pset[p], 0, p);
            put<int32_t>(pset[p], gL.psetOnlineCount, 16);
        }
        for (uint32_t c = 0; c < 32; c++) {
            array[c] = cpu[c].b;
            put<uint32_t>(cpu[c], gL.procCpuId, c);
            put<void *>(cpu[c], gL.procPrimary, cpu[c & ~1u].b);
            put<void *>(cpu[c], 0x28, pset[c / 16].b);
        }
        array[32] = cpu[32].b; array[33] = cpu[33].b;
        for (int c : { 32, 33 }) put<void *>(cpu[c], kActiveThread, stranger.b);
        memset(gOwner, 0, sizeof gOwner);
        noteOwner(stranger.b, strangers.b);
        rest(~0u);
        memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed); memset(gSeenPset, 0, sizeof gSeenPset);
        memset(gProcessor, 0, sizeof gProcessor); memset(gRankOf, 0, sizeof gRankOf); memset(gPrimaryOf, 0, sizeof gPrimaryOf);
        gRanked = 0; gBetterPset = nullptr; gRankOn = 1; gProcessorArray = array;
        gCanTell = true;
        gTscHz = 3300000000ull; setRest(0); gLoanRestTicks = ticksFor(kLoanRestMs);
        gOrg = fakeOrg; gGetThreadTask = fakeGetThreadTask; gCpuNumber = fakeCpuNumber;
        gKernelTask = kernelTaskObj.b; gState = 1; gPsets = 2; gMode = 1;
        resetCounters();
    }
    void rest(uint32_t cpus) {                         // these are idle
        idle = cpus;
        for (auto &p : pset) put<uint64_t>(p, gL.psetIdleCpus, idle);
        for (int c = 0; c < 32; c++) runs(c, cpus >> c & 1 ? idler : stranger);
    }
    void runs(int c, Obj &thread) { put<void *>(cpu[c], kActiveThread, thread.b); }
    void busy(std::initializer_list<int> cores) {      // both threads of these cores
        uint32_t cpus = ~0u;
        for (int c : cores) cpus &= ~(3u << (2 * c));
        rest(cpus);
    }
    int of(void *processor) { for (int c = 0; c < 32; c++) if (cpu[c].b == processor) return c; return processor ? -2 : -1; }

    // One placement: the kernel would start in `kernel`, with the thread's last CPU as the hint when
    // that is in the same pset. Returns the pset the search starts in, sets `at` to the hint.
    int at;
    int place(Obj &thread, int kernel, int last = -1) {
        orgReturn = pset[kernel].b;
        orgHint = last >= 0 && last / 16 == kernel ? cpu[last].b : nullptr;
        void *hint = nullptr;
        void *r = ccdChooseStartingPset(node.b, thread.b, &hint);
        at = of(hint);
        return r == pset[0].b ? 0 : r == pset[1].b ? 1 : -1;
    }
};
static void tick(int n = 1) { fakeTsc += (1ull << kTickShift) * n; }
static void works(Obj &thread, bool yes = true) { put<uint32_t>(thread, gL.threadCpuUsage, yes ? kHalfCore : kHalfCore - 1); }

// What selector 21 gives on this machine: CPU 0 and 8 share the first place, the second CCD is behind.
static const uint8_t kRanks[32] = { 236, 236, 221, 221, 226, 226, 206, 206, 236, 236, 216, 216, 211, 211, 231, 231,
                                    201, 201, 176, 176, 166, 166, 186, 186, 191, 191, 171, 171, 181, 181, 196, 196 };

static void rankingSuite() {
    Machine *m = new Machine;
    Obj task, th, other;
    const auto process = [&](int home) { makeTask(task, m->pset[home].b); makeThread(th, task); makeThread(other, task); };

    // Without a ranking the kernel's hint is all there is.
    process(0);
    CHECK(m->place(th, 0) == 0 && m->at == -1 && stat("ranked") == 0 && stat("best") == 0);
    CHECK(m->place(th, 0, 5) == 0 && m->at == 5);
    CHECK(takeRanking(kRanks, 32) && stat("ranked") == 32 && gBetterPset == m->pset[0].b);
    CHECK(!takeRanking(kRanks, 32));

    // A thread without a core: the best idle one, the later of two equals, and down the list as they
    // get busy. The second thread of a core counts for nothing.
    delete m; m = new Machine; takeRanking(kRanks, 32);
    process(0);
    CHECK(m->place(th, 0) == 0 && m->at == 8);
    m->busy({4});             CHECK(m->place(th, 0) == 0 && m->at == 0);
    m->busy({4, 0});          CHECK(m->place(th, 0) == 0 && m->at == 14);
    m->busy({4, 0, 7});       CHECK(m->place(th, 0) == 0 && m->at == 4);
    m->rest(~(1u << 8));      CHECK(m->place(th, 0) == 0 && m->at == 0);
    m->busy({0, 1, 2, 3, 4, 5, 7}); CHECK(m->place(th, 0) == 0 && m->at == 12);
    CHECK(stat("best") == 6);
    // None: the kernel's choice, whatever it is.
    m->busy({0, 1, 2, 3, 4, 5, 6, 7});
    CHECK(m->place(th, 0) == 0 && m->at == -1);
    CHECK(m->place(th, 0, 6) == 0 && m->at == 6 && stat("best") == 6);

    // A free last core is kept, also when the thread ran on its second half; a busy one is not, nor one
    // that is not recommended.
    m->rest(~0u);
    CHECK(m->place(th, 0, 6) == 0 && m->at == 6);
    CHECK(m->place(th, 0, 7) == 0 && m->at == 7);
    m->busy({3});
    CHECK(m->place(th, 0, 6) == 0 && m->at == 8);
    m->rest(~0u);
    put<uint64_t>(m->pset[0], gL.psetRecommended, 0xffff & ~(3ull << 6));
    CHECK(m->place(th, 0, 6) == 0 && m->at == 8);

    // Pulled home to the other CCD: its best core, never one of the CCD the kernel had in mind. Two
    // threads at work, so the process stays where it is.
    delete m; m = new Machine; takeRanking(kRanks, 32);
    process(1); works(th); works(other);
    for (int i = 0; i < 40; i++) {
        CHECK(m->place(th, 0, 6) == 1 && m->at == 16);
        CHECK(m->place(other, 1, 20) == 1 && m->at == 20);
        tick();
    }
    m->busy({8, 9, 10, 11, 12, 13, 14, 15});   // home full: the kernel's CCD, and its best core
    CHECK(m->place(th, 0) == 0 && m->at == 8 && stat("full") == 1);
    CHECK(stat("better") == 0 && stat("nohint") == 1);

    // One thread at work on CCD 1. The looks begin with its second tick, and the twelfth in a row that finds
    // nobody on the better CCD brings the process there, all of it. `looks` counts them up to the move.
    const auto alone = [&](int home) {
        delete m; m = new Machine; takeRanking(kRanks, 32);
        process(home); works(th);
        m->place(th, home);
    };
    const auto looks = [&](int most, int step = 1) {
        const int from = m->place(th, 1, 16);
        for (int n = 1; n <= most; n++) { tick(step); if (m->place(th, 1, 16) != from) return n; }
        return 0;
    };
    alone(1);
    CHECK(m->at == 16 && looks(11) == 0 && m->at == 16 && stat("better") == 0);
    CHECK(looks(1) == 1 && m->at == 8 && stat("better") == 1);
    CHECK(m->place(other, 1, 20) == 0 && m->at == 8 && stat("nohint") == 1);
    tick(5);
    CHECK(m->place(th, 0, 8) == 0 && m->at == 8 && stat("better") == 1);
    // The ticks need not be next to each other: a thread that works for long wakes up seldom.
    alone(1); CHECK(looks(40, 9) == 12);

    // A thread below half a core is not at work, nor is one of several.
    alone(1); works(th, false); CHECK(looks(60) == 0);
    alone(1); CHECK(looks(11) == 0);
    CHECK(m->place(other, 1, 20) == 1);
    CHECK(looks(40) == 13);                           // the tick with both of them, and twelve more
    alone(1); looks(5); works(th, false); looks(1); works(th); CHECK(looks(40) == 12);

    // Somebody on the better CCD, on one CPU, at one look: the count begins again.
    alone(1); CHECK(looks(11) == 0);
    m->rest(~(1u << 5)); CHECK(looks(1) == 0);
    m->rest(~0u);        CHECK(looks(40) == 12);
    alone(1); m->busy({3}); CHECK(looks(60) == 0 && stat("better") == 0);
    // At home they do not matter while they are others.
    alone(1); m->busy({8, 9, 10, 11, 12, 13}); CHECK(looks(40) == 12);

    // Another thread of the process at work somewhere, which has not woken up for ages: it stays, and goes
    // when that one is done. A thread nobody knows, or a CPU without a processor, may be one.
    alone(1); m->place(other, 1); m->busy({9}); m->runs(18, other); CHECK(looks(60) == 0);
    m->runs(18, m->stranger); CHECK(looks(40) == 1 && stat("better") == 1);
    alone(1); m->busy({9}); m->runs(19, other); CHECK(looks(60) == 0);
    alone(1); m->busy({9}); m->array[19] = nullptr; CHECK(looks(60) == 0);
    m->array[19] = m->cpu[19].b; CHECK(looks(40) == 1);
    alone(1); m->busy({9}); m->runs(18, th); m->runs(19, th); CHECK(looks(40) == 12);    // the CPU it is just leaving
    alone(1); gSeenPset[0] = nullptr; put<uint64_t>(node, gL.nodePsetMap, 0x7); CHECK(looks(60) == 0);   // a pset never seen
    put<uint64_t>(node, gL.nodePsetMap, 0x3);
    // Nor to a CCD that is offline.
    alone(1); put<int32_t>(m->pset[0], gL.psetOnlineCount, 0); CHECK(looks(60) == 0 && stat("better") == 0);
    alone(1); put<uint64_t>(m->pset[0], gL.psetRecommended, 0); CHECK(looks(60) == 0 && stat("better") == 0);

    // The loan ends when somebody runs there at twelve looks in a row, not at eleven, and not while another
    // thread of the process runs.
    const auto lent = [&] { alone(1); return looks(12) == 12; };
    CHECK(lent()); m->busy({2}); CHECK(looks(11) == 0);
    m->rest(~0u); CHECK(looks(1) == 0);
    m->busy({2}); CHECK(looks(11) == 0 && looks(1) == 1 && m->place(other, 1, 20) == 1);
    m->rest(~0u); CHECK(looks(40) == 13 && stat("better") == 2);    // `other` was at work in the first of them
    CHECK(lent()); noteOwner(other.b, task.b); m->busy({2}); m->runs(4, other); CHECK(looks(60) == 0);
    m->runs(4, m->stranger); CHECK(looks(40) == 1);
    // Or when the process wakes up after a second of rest; a thread that worked all that time did not rest.
    CHECK(lent()); works(th, false);
    tick(13); CHECK(m->place(th, 0, 8) == 0);
    tick(14); CHECK(m->place(th, 0, 8) == 1 && m->at == 16);
    tick(1);  CHECK(m->place(th, 1, 16) == 1);
    CHECK(lent()); tick(14); CHECK(m->place(th, 0, 8) == 0);
    CHECK(lent()); works(other, false); tick(14); CHECK(m->place(other, 0, 8) == 1);
    CHECK(lent()); works(other); tick(14); CHECK(m->place(other, 0, 8) == 0);
    CHECK(lent()); works(th, false); noteOwner(other.b, task.b); m->busy({9}); m->runs(18, other);
    tick(14); CHECK(m->place(th, 0, 8) == 0);
    // A CCD that went offline lends nothing.
    CHECK(lent()); put<int32_t>(m->pset[0], gL.psetOnlineCount, 0);
    CHECK(m->place(th, 1, 16) == 1);
    // Switched off, a loan counts for nothing, and it is over when the switch comes back.
    struct sysctl_req w = { (void *)1 };
    CHECK(lent());
    g_test_int_in = 0; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0);
    CHECK(m->place(th, 1, 16) == 1 && m->at == 16);
    g_test_int_in = 1; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0);
    CHECK(m->place(th, 1, 16) == 1 && m->at == 16);
    // What was noted before a time without any rule is not used after it.
    CHECK(mayRun(node.b, task.b, th.b) == false);
    m->busy({9}); CHECK(mayRun(node.b, task.b, th.b) == true);
    noteOwner(m->stranger.b, m->strangers.b); CHECK(mayRun(node.b, task.b, th.b) == false);
    // The other rule was on all the time: the notes stay.
    setRest(1000);
    g_test_int_in = 0; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0);
    g_test_int_in = 1; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0 && mayRun(node.b, task.b, th.b) == false);
    setRest(0);
    // Two threads share a place in the table: the one before is not known any more, never taken for the other.
    {
        // The addresses are only compared, so any will do.
        void *twin = nullptr;
        for (uint64_t at = 1ull << 44; twin == nullptr && at < 1ull << 45; at += 32)
            if (&ownerSlot(tagOf(reinterpret_cast<void *>(at))) == &ownerSlot(tagOf(m->stranger.b))) twin = reinterpret_cast<void *>(at);
        CHECK(twin != nullptr);
        noteOwner(twin, task.b); CHECK(mayRun(node.b, task.b, th.b) == true);
        noteOwner(twin, m->strangers.b); CHECK(mayRun(node.b, task.b, th.b) == true);
    }

    // On the better CCD already: a lone thread at work leaves a slow core for a clearly better one, once a
    // tick at most. 231 against 236 is not worth its caches, 206 is.
    alone(0);
    tick();
    CHECK(m->place(th, 0, 14) == 0 && m->at == 14);
    CHECK(m->place(th, 0, 6) == 0 && m->at == 6);
    tick();
    CHECK(m->place(th, 0, 6) == 0 && m->at == 8);
    CHECK(m->place(other, 0, 2) == 0 && m->at == 2);
    tick();
    CHECK(m->place(th, 0, 6) == 0 && m->at == 6);   // two threads were at work in the tick before
    works(th, false); tick();
    CHECK(m->place(th, 0, 6) == 0 && m->at == 6);   // and a daemon keeps its core
    CHECK(looks(60) == 0 && stat("better") == 0);

    // The switch: everything as without the ranking.
    g_test_int_in = 2; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == EINVAL && gRankOn == 1);
    g_test_int_in = 0; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0 && gRankOn == 0 && stat("ranked") == 0);
    const uint64_t before = stat("best");
    process(1);
    for (int i = 0; i < 4; i++) { CHECK(m->place(th, 0) == 0 && m->at == -1); tick(); }   // home as given to the task above
    CHECK(m->place(th, 0, 6) == 0 && m->at == 6 && stat("best") == before && stat("better") == 0);
    g_test_int_in = 1; CHECK(ccdRankSysctl(nullptr, nullptr, 0, &w) == 0 && gRankOn == 1);

    // Threads the kext leaves alone keep the kernel's answer, and so does a caller without a hint.
    Obj odd;
    makeThread(odd, task, 97);                      CHECK(m->place(odd, 0, 6) == 0 && m->at == 6);
    makeThread(odd, task, 31, (void *)0x1234);      CHECK(m->place(odd, 0) == 0 && m->at == -1);
    makeThread(odd, kernelTaskObj);                 CHECK(m->place(odd, 0) == 0 && m->at == -1);
    orgReturn = m->pset[0].b; orgHint = nullptr;
    CHECK(ccdChooseStartingPset(node.b, th.b, nullptr) == m->pset[0].b);

    // A ranking that does not fit the machine is refused whole.
    const auto refused = [&](const uint8_t *ranks, size_t cpus) {
        const bool taken = takeRanking(ranks, cpus);
        process(1);
        const bool plain = m->place(th, 1) == 1 && m->at == -1;
        tick();
        return !taken && plain && m->place(th, 1) == 1 && m->at == -1 && stat("ranked") == 0;
    };
    uint8_t ranks[65];
    memset(ranks, 200, sizeof ranks);
    delete m; m = new Machine;                               CHECK(refused(ranks, 32));       // all the same
    delete m; m = new Machine;                               CHECK(refused(ranks, 65));
    delete m; m = new Machine;                               CHECK(refused(kRanks, 0));
    delete m; m = new Machine; memcpy(ranks, kRanks, 32); ranks[31] = 0; CHECK(refused(ranks, 32));
    delete m; m = new Machine; gProcessorArray = nullptr;    CHECK(refused(kRanks, 32));
    delete m; m = new Machine; m->array[31] = nullptr;       CHECK(refused(kRanks, 32));
    delete m; m = new Machine; put<uint32_t>(m->cpu[9], gL.procCpuId, 10);         CHECK(refused(kRanks, 32));
    delete m; m = new Machine; put<void *>(m->cpu[9], gL.procPrimary, nullptr);    CHECK(refused(kRanks, 32));
    delete m; m = new Machine; put<void *>(m->cpu[9], gL.procPrimary, node.b);     CHECK(refused(kRanks, 32));
    delete m; m = new Machine; put<void *>(m->cpu[9], 0x28, nullptr);              CHECK(refused(kRanks, 32));
    // A last CPU without a rank is left alone.
    delete m; m = new Machine; takeRanking(kRanks, 16);
    process(1); m->place(other, 1); m->rest(0x55555555); CHECK(m->place(th, 1, 20) == 1 && m->at == 20);
    put<uint32_t>(m->cpu[20], gL.procCpuId, 100000); CHECK(m->place(th, 1, 20) == 1 && m->at == 20);
    // Nor is a core used that is in another pset by now.
    delete m; m = new Machine; takeRanking(kRanks, 32);
    put<void *>(m->cpu[8], 0x28, m->pset[1].b);
    process(0); CHECK(m->place(th, 0) == 0 && m->at == -1);

    // The way in: published before this kext waits for it, or after; something else is no ranking.
    OSData data;
    memcpy(data.bytes, kRanks, 32); data.length = 32;
    for (bool first : { true, false }) {
        delete m; m = new Machine;
        IOService::published = nullptr;
        if (first) IOService::publish("AMDRyzenCoreRanking", &data);
        awaitRanking();
        if (!first) {
            CHECK(gRanked == 0);
            OSObject nothing;
            IOService::publish("IOBSD", &nothing);
            IOService::publish("AMDRyzenCoreRanking", &nothing);
            CHECK(gRanked == 0 && !IOService::notifier.removed && nothing.references == 1);
            IOService::publish("AMDRyzenCoreRanking", &data);
        }
        CHECK(gRanked == 32 && IOService::notifier.removed && data.references == 1);
    }

    // The ranking arrives while every CPU is placing threads: a hint is none or a core of the pset the
    // search starts in.
    delete m; m = new Machine;
    orgHint = nullptr; orgReturn = m->pset[0].b;
    static Obj tasks[64], loners[16];
    for (int i = 0; i < 64; i++) makeTask(tasks[i], m->pset[i & 1].b);
    for (auto &loner : loners) makeTask(loner, m->pset[1].b);
    std::atomic<int> wrong{0}, hinted{0};
    std::vector<std::thread> cpus;
    for (int w = 0; w < 16; w++) cpus.emplace_back([&, w] {
        fakeCpu = w;
        Obj mine, lone;
        makeThread(lone, loners[w]); works(lone);
        for (int n = 0; n < 20000; n++) {
            if (n % 200 == 0) tick();
            makeThread(mine, tasks[(n * 7 + w) & 63]);
            void *hint = nullptr, *r = ccdChooseStartingPset(node.b, (n & 1 ? lone : mine).b, &hint);
            const int c = m->of(hint);
            if (c >= 0) hinted++;
            if (c == -2 || (r != m->pset[0].b && r != m->pset[1].b) || (c >= 0 && r != m->pset[c / 16].b)) wrong++;
        }
    });
    CHECK(takeRanking(kRanks, 32));
    for (auto &t : cpus) t.join();
    CHECK(wrong.load() == 0 && hinted.load() > 0 && stat("better") > 0);
    fakeCpu = 0;
    delete m;
    gRanked = 0; gProcessorArray = nullptr; gBetterPset = nullptr;
}

static void restSuite() {
    Machine *m = new Machine;
    Obj task, th, other;
    const auto process = [&](int home) { makeTask(task, m->pset[home].b); makeThread(th, task); makeThread(other, task); };
    // The process is awake on CCD 0, CCD 1 has been seen, and then CCD 0 fills up to `busy` cores.
    const auto start = [&](int restMs, std::initializer_list<int> busy) {
        delete m; m = new Machine;
        setRest(restMs);
        Obj seen; makeTask(seen, m->pset[1].b); makeThread(th, seen); m->place(th, 1);
        process(0);
        m->place(th, 0); m->place(other, 0);
        m->busy(busy);
    };

    // 1000 ms at 3.3 GHz are 12.3 ticks: 13 whole ones, and one more for the tick already begun.
    setRest(1000); CHECK(gRestTicks == 14);
    setRest(100);  CHECK(gRestTicks == 3);
    setRest(60000); CHECK(gRestTicks == 739);
    setRest(0);    CHECK(gRestTicks == 0);

    // Five of eight cores busy: a process that keeps waking up stays, one that rested goes, once, and all
    // of its threads with it.
    start(1000, {0, 1, 2, 3, 4});
    for (int i = 0; i < 40; i++) { tick(13); CHECK(m->place(i & 1 ? th : other, 0) == 0); }
    CHECK(stat("rested") == 0);
    tick(14);
    CHECK(m->place(th, 0, 10) == 1 && m->at == -1 && stat("rested") == 1);
    CHECK(m->place(other, 0, 12) == 1 && stat("nohint") == 2);
    tick(100);
    CHECK(m->place(th, 1, 20) == 1 && m->at == 20 && stat("rested") == 1);
    // And back when things are the other way round.
    m->busy({8, 9, 10, 11, 12, 13, 14});
    tick(100);
    CHECK(m->place(th, 1, 20) == 0 && stat("rested") == 2);

    // Half busy is not enough to leave, half idle is not enough to go to.
    start(1000, {0, 1, 2, 3});
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    m->busy({0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11});
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    m->busy({0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10});
    tick(20); CHECK(m->place(th, 0) == 1 && stat("rested") == 1);
    // Nor to a CCD that went offline.
    start(1000, {0, 1, 2, 3, 4});
    put<int32_t>(m->pset[1], gL.psetOnlineCount, 0);
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);

    // The process fills its CCD itself, with threads that have not woken up for ages: it did not rest, and
    // they are no crowd. One of them is enough, or one nobody knows; when they are gone it goes.
    start(1000, {0, 1, 2, 3, 4});
    for (int c : { 0, 2, 4, 6, 8 }) m->runs(c, other);
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    for (int c : { 0, 2, 4, 6 }) m->runs(c, m->stranger);
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    Obj unknown; m->runs(8, unknown);
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    m->runs(8, m->stranger);
    tick(20); CHECK(m->place(th, 0) == 1 && stat("rested") == 1);
    // Without xnu's table of processors nobody can tell.
    start(1000, {0, 1, 2, 3, 4});
    gProcessorArray = nullptr;
    tick(20); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    // A kernel thread is known as one.
    start(1000, {0, 1, 2, 3, 4});
    Obj kernel; makeThread(kernel, kernelTaskObj); m->place(kernel, 0); m->runs(3, kernel);
    tick(20); CHECK(m->place(th, 0) == 1 && stat("rested") == 1);

    // Another CPU stored the next tick between this one's look at the clock and at the slot: no rest at all.
    CHECK(ticksSince(7, 7) == 0 && ticksSince(8, 7) == 1 && ticksSince(7, 8) == 0 && ticksSince(7, 9) == UINT32_MAX - 1);
    CHECK(ticksSince(0, UINT32_MAX) == 1 && ticksSince(UINT32_MAX, 0xabc00000000ull) == 0);
    start(1000, {0, 1, 2, 3, 4});
    tick(1); CHECK(m->place(th, 0) == 0);
    fakeTsc -= 1ull << kTickShift; CHECK(m->place(other, 0) == 0 && stat("rested") == 0);
    fakeTsc += 1ull << kTickShift; CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    // Nor does the late one set the tick back: the next placement would look like the first of a new one.
    {
        const auto home = [&](uint32_t tag) { return homeFor(task.b, tag, 0); };
        tick(2); CHECK(home(3).rested == 2);
        fakeTsc -= 1ull << kTickShift; CHECK(home(5).rested == 0);
        fakeTsc += 1ull << kTickShift; CHECK(home(3).rested == 0);
        tick(1); CHECK(home(3).rested == 1 && !home(3).alone);
    }

    // The time stamp counter starts again after S3: everything has rested.
    tick(500);
    start(1000, {0, 1, 2, 3, 4});
    const unsigned long long before = fakeTsc.load();
    fakeTsc = 0;
    CHECK(m->place(th, 0) == 1 && stat("rested") == 1);
    CHECK(m->place(other, 0) == 1 && stat("rested") == 1);
    fakeTsc = before;

    // The switch.
    start(0, {0, 1, 2, 3, 4});
    tick(100000); CHECK(m->place(th, 0) == 0 && stat("rested") == 0);
    struct sysctl_req w = { (void *)1 };
    for (int bad : { -1, 1, 99, 60001 }) { g_test_int_in = bad; CHECK(ccdRestSysctl(nullptr, nullptr, 0, &w) == EINVAL && gRestTicks == 0); }
    g_test_int_in = 250; CHECK(ccdRestSysctl(nullptr, nullptr, 0, &w) == 0 && gRestMs == 250 && gRestTicks == 5);
    tick(5); CHECK(m->place(th, 0) == 1 && stat("rested") == 1);
    g_test_int_in = 0; CHECK(ccdRestSysctl(nullptr, nullptr, 0, &w) == 0 && gRestTicks == 0);

    // Of several quiet CCDs, the most idle one. Three psets of eight cores.
    start(1000, {0, 1, 2, 3, 4, 8, 9});
    Obj third, seen;
    memset(third.b, 0, sizeof third.b);
    put<uint64_t>(third, gL.psetPrimaryMap, 0x5555ull << 32); put<uint64_t>(third, gL.psetRecommended, 0xffffull << 32);
    put<uint64_t>(third, gL.psetIdleCpus, 0xfffcull << 32); put<uint32_t>(third, 0, 2); put<int32_t>(third, gL.psetOnlineCount, 16);
    put<uint64_t>(node, gL.nodePsetMap, 0x7);
    makeTask(seen, third.b); makeThread(other, seen);
    orgReturn = third.b; orgHint = nullptr; ccdChooseStartingPset(node.b, other.b, nullptr);
    tick(20);
    orgReturn = m->pset[0].b;
    CHECK(ccdChooseStartingPset(node.b, th.b, nullptr) == third.b && stat("rested") == 1);
    m->busy({0, 1, 2, 3, 4});     // the second CCD has all eight now, the third seven
    makeTask(task, m->pset[0].b); memset(gHome, 0, sizeof gHome); memset(gUsed, 0, sizeof gUsed);
    ccdChooseStartingPset(node.b, th.b, nullptr);
    tick(20);
    CHECK(ccdChooseStartingPset(node.b, th.b, nullptr) == m->pset[1].b && stat("rested") == 2);
    put<uint64_t>(node, gL.nodePsetMap, 0x3);

    // Both rules: after a rest the loan is over first, and then the home counts like any other.
    delete m; m = new Machine; takeRanking(kRanks, 32); setRest(1000);
    process(1); works(th); m->place(th, 1);
    for (int i = 0; i < 12; i++) { tick(); m->place(th, 1, 16); }
    CHECK(stat("better") == 1 && m->place(th, 0, 8) == 0);
    // Working in one long slice it keeps the loan, and the crowd at home is no reason to move there for good.
    m->busy({8, 9, 10, 11, 12});
    tick(14); CHECK(m->place(th, 0, 8) == 0 && stat("rested") == 0);
    m->rest(~0u);
    works(th, false);
    tick(14); CHECK(m->place(th, 0, 8) == 1 && stat("rested") == 0);
    m->busy({8, 9, 10, 11, 12});
    tick(14); CHECK(m->place(th, 1, 20) == 0 && stat("rested") == 1);
    m->rest(~0u);
    tick(14); CHECK(m->place(th, 0, 8) == 0 && stat("rested") == 1);   // now its own
    delete m;
    gRanked = 0; gProcessorArray = nullptr; gBetterPset = nullptr; gRankOn = 0; setRest(0);
}

int main() {
    installPath();
    layoutTables();
    for (size_t i = 0; i < arrsize(kLayouts); i++) {
        gL = kLayouts[i];
        printf("-- %s\n", gL.name);
        runSuite();
        rankingSuite();
        restSuite();
    }
    printf("%s (%d checks, %d failed)\n", failures ? "TESTS FAILED" : "TESTS OK", checks, failures);
    return failures != 0;
}
