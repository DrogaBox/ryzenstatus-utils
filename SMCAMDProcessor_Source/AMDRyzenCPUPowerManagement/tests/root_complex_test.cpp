//
//  The way to the SMN registers: always the AMD root complex at 00:00.0, and
//  never a host bridge of another maker. run.sh cuts getPCIService(),
//  smnRead32() and smnWrite32() out of the driver (generated/root_complex.inc).
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>
#include <vector>

using UInt8 = uint8_t;
using UInt32 = uint32_t;
static constexpr UInt8 kIOPCIConfigVendorID = 0;
static constexpr uint32_t kSMN_INDEX_REGISTER = 0x60;
static constexpr uint16_t kAMD_HOST_BRIDGE_VENDOR = 0x1022;
#define OSDynamicCast(type, object) dynamic_cast<type *>(object)
static void IOLog(const char *, ...) {}
struct IOSimpleLock {};
static void IOSimpleLockLock(IOSimpleLock *) {}
static void IOSimpleLockUnlock(IOSimpleLock *) {}

union IOPCIAddressSpace { UInt32 bits; };
struct OSObject { virtual ~OSObject() = default; void release() {} void retain() {} };
struct OSDictionary : OSObject {};

// The machine: what sits at 00:00.0, and every access that went there.
static uint16_t gRootVendor;
static int gRootWrites, gOtherAccesses;

struct IOPCIDevice : OSObject {
    uint16_t vendor;
    uint8_t bus, device, function;
    IOPCIDevice(uint16_t v, uint8_t b, uint8_t d, uint8_t f) : vendor(v), bus(b), device(d), function(f) {}
    uint16_t configRead16(UInt8 offset) { return offset == kIOPCIConfigVendorID ? vendor : 0; }
    uint8_t getBusNumber() { return bus; }
    uint8_t getDeviceNumber() { return device; }
    uint8_t getFunctionNumber() { return function; }
    // As IOPCIFamily: with an address space, the bus is asked, not this device.
    UInt32 configRead32(IOPCIAddressSpace space, UInt8 offset) {
        if (space.bits) { gOtherAccesses++; return 0xFFFFFFFF; }
        return offset == kIOPCIConfigVendorID ? (0x14800000u | gRootVendor) : 0x1234;
    }
    void configWrite32(IOPCIAddressSpace space, UInt8, UInt32) { space.bits ? gOtherAccesses++ : gRootWrites++; }
};

static std::vector<IOPCIDevice *> gDevices;
struct OSIterator : OSObject {
    size_t next = 0;
    OSObject *getNextObject() { return next < gDevices.size() ? gDevices[next++] : nullptr; }
};

struct AMDRyzenCPUPowerManagement {
    IOPCIDevice *fIOPCIDevice = nullptr;
    IOSimpleLock lock, *pciConfigLock = &lock;
    OSDictionary *serviceMatching(const char *) { static OSDictionary d; return &d; }
    void waitForMatchingService(OSDictionary *) {}
    OSIterator iterator;
    OSIterator *getMatchingServices(OSDictionary *) { iterator.next = 0; return &iterator; }
    bool getPCIService();
    uint32_t smnRead32(uint32_t addr);
    void smnWrite32(uint32_t addr, uint32_t val);
};

#include "root_complex.inc"

static int gChecks, gFailures;

static void expect(uint16_t rootVendor, std::initializer_list<IOPCIDevice *> devices, bool found, const char *what) {
    gRootVendor = rootVendor;
    gRootWrites = gOtherAccesses = 0;
    gDevices = devices;
    AMDRyzenCPUPowerManagement kext;
    const bool got = kext.getPCIService();
    kext.smnRead32(0x59800);
    kext.smnWrite32(0x3B10524, 1);
    gChecks++;
    if (got != found || gOtherAccesses || (gRootWrites != 0) != (rootVendor == 0x1022 && found)) {
        gFailures++;
        printf("FAIL %s: found %d, %d writes to 00:00.0 (vendor %04X), %d elsewhere\n", what, got, gRootWrites, rootVendor,
               gOtherAccesses);
    }
}

int main() {
    IOPCIDevice root(0x1022, 0, 0, 0), bridge(0x1022, 0, 1, 1), usb(0x1022, 11, 0, 3), gpu(0x1002, 45, 0, 0),
        nic(0x8086, 5, 0, 0), intelRoot(0x8086, 0, 0, 0);
    expect(0x1022, { &gpu, &usb, &bridge, &root }, true, "a Ryzen board");
    expect(0x1022, { &gpu, &usb, &bridge }, true, "00:00.0 not published yet");
    expect(0x8086, { &intelRoot, &usb, &nic }, false, "a virtual machine with an AMD USB controller");
    expect(0x8086, { &intelRoot, &nic }, false, "no AMD device");
    printf("root complex: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
