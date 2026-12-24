//
//  The chipset's reset status register: which machines it is read on, that it
//  is one aligned 32-bit read of the right address and never a write, and what
//  selector 109 answers. run.sh cuts readResetStatus() and the selector out of
//  the driver (reset_status*.inc).
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define OSSafeReleaseNULL(object) do { if (object) (object)->release(); (object) = nullptr; } while (0)
using IOPhysicalAddress = uint64_t;
using IOReturn = int;
enum { kIODirectionIn = 1, kIODirectionOut = 2 };
enum { kIOMapAnywhere = 1, kIOMapReadOnly = 2, kIOMapInhibitCache = 4 };
enum { kIOReturnSuccess = 0, kIOReturnNoDevice = -1 };
static int kernel_task;

static int gLiveObjects, gMappings;
static bool gNoDescriptor, gNoMapping;
static uint32_t *gPage;         // what the chipset holds; a write to it faults

struct OSObject {
    OSObject() { gLiveObjects++; }
    virtual ~OSObject() { gLiveObjects--; }
    void release() { delete this; }
};
struct IOMemoryMap : OSObject { uint64_t getVirtualAddress() { return (uint64_t)(gPage + 0xC0 / 4); } };

static uint64_t gAddress;
static size_t gLength;
static int gDirection, gOptions;
struct IOMemoryDescriptor : OSObject {
    static IOMemoryDescriptor *withPhysicalAddress(IOPhysicalAddress address, size_t length, int direction) {
        gAddress = address; gLength = length; gDirection = direction;
        return gNoDescriptor ? nullptr : new IOMemoryDescriptor;
    }
    IOMemoryMap *createMappingInTask(int, int, int options) {
        gOptions = options;
        gMappings++;
        return gNoMapping ? nullptr : new IOMemoryMap;
    }
};
struct AMDRyzenCPUPowerManagement {
    uint32_t resetStatus = 0;
    bool resetStatusRead = false;
    static bool readResetStatus(uint8_t family, uint32_t features, uint32_t &status);
};
#include "reset_status.inc"

struct Arguments { uint32_t scalarOutputCount; uint64_t scalarOutput[16]; uint32_t structureOutputSize; };
static IOReturn externalMethod(uint32_t selector, Arguments *arguments, AMDRyzenCPUPowerManagement *provider) {
    switch (selector) {
#include "reset_status_selector.inc"
    }
    return kIOReturnSuccess;
}

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static void chipsetHolds(uint32_t value) {
    mprotect(gPage, (size_t)getpagesize(), PROT_READ | PROT_WRITE);
    memset(gPage, 0xA5, (size_t)getpagesize());
    gPage[0xC0 / 4] = value;
    mprotect(gPage, (size_t)getpagesize(), PROT_READ);
    gMappings = 0;
}

int main() {
    gPage = (uint32_t *)mmap(nullptr, (size_t)getpagesize(), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    uint32_t status = 0x1234;

    for (const uint8_t family : { 0x17, 0x19, 0x1A }) {
        chipsetHolds(0x00080800);
        status = 0;
        CHECK(AMDRyzenCPUPowerManagement::readResetStatus(family, 0x7FFFFFFF, status) && status == 0x00080800,
              "family %02Xh reads 0x%08X", family, status);
        CHECK(gAddress == 0xFED803C0 && gLength == 4 && gDirection == kIODirectionIn, "%zu bytes at 0x%llX",
              gLength, (unsigned long long)gAddress);
        CHECK(gOptions == (kIOMapAnywhere | kIOMapInhibitCache | kIOMapReadOnly), "mapped with %d", gOptions);
        CHECK(gMappings == 1, "%d mappings", gMappings);
    }
    chipsetHolds(0);
    CHECK(AMDRyzenCPUPowerManagement::readResetStatus(0x19, 0, status) && status == 0, "0 is an answer: nothing recorded");

    // Machines where the address is not that register: nothing is touched.
    status = 0x1234;
    chipsetHolds(0x00000002);
    for (const uint8_t family : { 0x00, 0x06, 0x10, 0x15, 0x16 })
        CHECK(!AMDRyzenCPUPowerManagement::readResetStatus(family, 0, status), "family %02Xh is not read", family);
    CHECK(!AMDRyzenCPUPowerManagement::readResetStatus(0x19, 0x80000000, status), "a virtual machine is not read");
    CHECK(gMappings == 0 && status == 0x1234, "%d mappings, 0x%X", gMappings, status);

    chipsetHolds(0xFFFFFFFF);
    CHECK(!AMDRyzenCPUPowerManagement::readResetStatus(0x19, 0, status) && status == 0x1234, "all ones is not an answer");
    chipsetHolds(0x00000002);
    gNoMapping = true;
    CHECK(!AMDRyzenCPUPowerManagement::readResetStatus(0x19, 0, status) && status == 0x1234, "no mapping, no answer");
    gNoDescriptor = true;
    CHECK(!AMDRyzenCPUPowerManagement::readResetStatus(0x19, 0, status) && status == 0x1234, "no descriptor, no answer");
    CHECK(gLiveObjects == 0, "%d objects left behind", gLiveObjects);

    AMDRyzenCPUPowerManagement kext;
    Arguments arguments { 1, { 77 }, 0 };
    CHECK(externalMethod(109, &arguments, &kext) == kIOReturnNoDevice && arguments.scalarOutput[0] == 77,
          "not read: there is no such device");
    kext.resetStatusRead = true;
    kext.resetStatus = 0x82000002;
    CHECK(externalMethod(109, &arguments, &kext) == kIOReturnSuccess && arguments.scalarOutputCount == 1
          && arguments.scalarOutput[0] == 0x82000002, "selector 109 hands out 0x%llX", (unsigned long long)arguments.scalarOutput[0]);

    printf("reset status: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures != 0;
}
