//
//  Which SMCAMDProcessor runs beside which AMDRyzenCPUPowerManagement: only the
//  same version, from 3.50.0 on. Both rules are here, the kernel's own and the
//  driver's, whose very lines run.sh cuts out. The values of this version come
//  from the two Info.plist files, those of 3.48.0 and 3.49.0 from the released
//  kexts.
//
//  usage: kext_pair_test <driver version> <its compatible version>
//             <plugin version> <driver version it asks for> <key in its personality>
//             <key in the driver's personality>
//

#include <map>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include "../KextPair.hpp"

struct OSObject { virtual ~OSObject() {} };
struct OSString : OSObject {
    std::string text;
    OSString(const char *t) : text(t) {}
    const char *getCStringNoCopy() const { return text.c_str(); }
};
struct OSNumber : OSObject {};
struct OSDictionary {
    std::map<std::string, OSObject *> entries;
    OSObject *getObject(const char *key) { auto e = entries.find(key); return e == entries.end() ? nullptr : e->second; }
};
#define OSDynamicCast(type, object) dynamic_cast<type *>(object)
using UInt32 = unsigned int;
static bool OSCompareAndSwap(UInt32 from, UInt32 to, UInt32 *at) { if (*at != from) return false; *at = to; return true; }
static int gLines;
static std::string gLine;
__attribute__((format(printf, 1, 2))) static void IOLog(const char *format, ...) {
    char line[512];
    va_list args;
    va_start(args, format);
    vsnprintf(line, sizeof(line), format, args);
    va_end(args);
    gLine = line;
    gLines++;
}
static bool gFamilyMatches = true;
struct IOService {
    OSDictionary properties;   // what the kernel copies from the driver's personality
    OSObject *getProperty(const char *key) { return properties.getObject(key); }
    bool matchPropertyTable(OSDictionary *) { return gFamilyMatches; }
};
struct AMDRyzenCPUPowerManagement : IOService {
    UInt32 pluginRefused = 0;
    bool matchPropertyTable(OSDictionary *table);
};
#include "kext_pair.inc"

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

struct Driver { std::string version, compatible; bool asksThePlugin; std::string key; };
struct Plugin { std::string version, asks, key; };

static long number(const std::string &v) {
    int a = 0, b = 0, c = 0;
    if (sscanf(v.c_str(), "%d.%d.%d", &a, &b, &c) != 3) return -1;
    return a * 1000000L + b * 1000L + c;
}

// OSKext::isCompatibleWithVersion(): the version asked for is held against the
// version found and never against its compatible version.
static bool kernelLoads(const Plugin &p, const Driver &d) {
    return number(d.compatible) >= 0 && number(d.compatible) <= number(d.version) && number(p.asks) <= number(d.version);
}
static bool matches(const Plugin &p, const Driver &d) {
    if (!d.asksThePlugin) return true;
    OSString className("SMCAMDProcessor"), key(p.key.c_str());
    OSDictionary table;
    table.entries["IOClass"] = &className;
    if (!p.key.empty()) table.entries["AMDRyzenDriverVersion"] = &key;
    OSString own(d.key.c_str());
    AMDRyzenCPUPowerManagement driver;
    if (!d.key.empty()) driver.properties.entries["AMDRyzenDriverVersion"] = &own;
    return driver.matchPropertyTable(&table);
}
static bool runs(const Plugin &p, const Driver &d) { return matches(p, d) && kernelLoads(p, d); }

int main(int argc, char **argv) {
    if (argc != 7) return 2;
    const Driver now { argv[1], argv[2], true, argv[6] };
    const Plugin plugin { argv[3], argv[4], argv[5] };
    CHECK(now.version == plugin.version, "one version for both: %s, %s", now.version.c_str(), plugin.version.c_str());
    CHECK(now.compatible == now.version, "the driver is compatible with %s only", now.version.c_str());
    CHECK(now.key == now.version, "the driver's personality names %s, not \"%s\"", now.version.c_str(), now.key.c_str());
    CHECK(plugin.asks == now.version && plugin.key == now.version, "the plugin asks for %s and names %s",
          plugin.asks.c_str(), plugin.key.c_str());

    // What a Mac can have after any update that replaced one, both or none.
    const Driver drivers[] = { { "3.48.0", "3.16.0", false, "" }, { "3.49.0", "3.16.0", false, "" }, now,
                               { "3.99.0", "3.99.0", true, "3.99.0" } };
    const Plugin plugins[] = { { "3.48.0", "3.16.0", "" }, { "3.49.0", "3.16.0", "" }, plugin, { "3.99.0", "3.99.0", "3.99.0" } };
    for (const Driver &d : drivers) {
        for (const Plugin &p : plugins) {
            const bool both = d.version == p.version;
            // Two old ones of different versions are out of reach from here.
            if (!both && !d.asksThePlugin && p.key.empty()) continue;
            CHECK(runs(p, d) == both, "plugin %s beside driver %s %s", p.version.c_str(), d.version.c_str(),
                  both ? "must run" : "must stay off");
        }
    }
    // The kernel alone would let this one in, which is why the driver looks.
    CHECK(kernelLoads(plugins[1], now), "the kernel does not refuse an old plugin beside a new driver");

    CHECK(!matches(plugin, { now.version, now.compatible, true, "" }), "a driver that does not know its version");

    // Everybody else who matches on the driver, and the log.
    OSString own(now.key.c_str());
    AMDRyzenCPUPowerManagement driver;
    driver.properties.entries["AMDRyzenDriverVersion"] = &own;
    OSDictionary table;
    gLines = 0;
    CHECK(driver.matchPropertyTable(&table), "the app looks the driver up by its class alone");
    OSString other("AMDRyzenCPUPMUserClient");
    table.entries["IOClass"] = &other;
    CHECK(driver.matchPropertyTable(&table), "another class");
    OSString longer("SMCAMDProcessorX");
    table.entries["IOClass"] = &longer;
    CHECK(driver.matchPropertyTable(&table), "a longer name is another class");
    OSNumber odd;
    table.entries["IOClass"] = &odd;
    CHECK(driver.matchPropertyTable(&table) && gLines == 0, "a class that is no string, and nothing in the log");
    OSString ours("SMCAMDProcessor");
    table.entries["IOClass"] = &ours;
    table.entries["AMDRyzenDriverVersion"] = &odd;
    CHECK(!driver.matchPropertyTable(&table), "a version that is no string");
    CHECK(!driver.matchPropertyTable(&table) && gLines == 1, "the log says it once (%d)", gLines);
    CHECK(gLine.find("3.49.0 or older") != std::string::npos && gLine.find(now.version) != std::string::npos, "%s", gLine.c_str());
    gFamilyMatches = false;
    table.entries.clear();
    CHECK(!driver.matchPropertyTable(&table), "what IOService refuses stays refused");

    printf("kext pair: %d checks, %d failed\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
