//
//  The motherboard's name: from OpenCore's variables, or from the firmware's
//  own SMBIOS tables when those are not there. run.sh cuts readFirmwareBoard()
//  and fetchOEMBaseBoardInfo() out of the driver (firmware_board.inc) and this
//  file gives them a machine: physical memory, a device tree and variables.
//

#include "../FirmwareBoard.hpp"

#include <map>
#include <stdio.h>
#include <stdlib.h>
#include <string>
#include <vector>

#define BASEBOARD_STRING_MAX 64
#define OC_OEM_VENDOR_VARIABLE_NAME u"oem-vendor"
#define OC_OEM_BOARD_VARIABLE_NAME u"oem-board"
#define EFI_SUCCESS 0
#define OSDynamicCast(type, object) dynamic_cast<type *>(object)
#define OSSafeReleaseNULL(object) do { if (object) (object)->release(); (object) = nullptr; } while (0)
static void IOLog(const char *, ...) {}
static void *IOMalloc(size_t size) { return malloc(size); }
static void IOFree(void *p, size_t) { free(p); }
using IOPhysicalAddress = uint64_t;
enum { kIODirectionIn, kIOMapAnywhere = 1, kIOMapReadOnly = 2 };
static int kernel_task;

static std::map<uint64_t, std::vector<uint8_t>> gMemory;
static std::map<std::string, uint64_t> gTree;
static std::map<std::u16string, std::string> gVariables;
static int gLiveObjects;

struct OSObject {
    OSObject() { gLiveObjects++; }
    virtual ~OSObject() { gLiveObjects--; }
    void release() { delete this; }
};
struct IOMemoryMap : OSObject {
    std::vector<uint8_t> bytes;
    uint64_t getVirtualAddress() { return (uint64_t)bytes.data(); }
};
struct IOMemoryDescriptor : OSObject {
    uint64_t address = 0;
    size_t length = 0;
    static IOMemoryDescriptor *withPhysicalAddress(IOPhysicalAddress a, size_t l, int) {
        auto *md = new IOMemoryDescriptor;
        md->address = a; md->length = l;
        return md;
    }
    IOMemoryMap *createMappingInTask(int, int, int) {
        const auto it = gMemory.find(address);
        if (it == gMemory.end()) return nullptr;
        auto *map = new IOMemoryMap;
        map->bytes = it->second;
        map->bytes.resize(length, 0xA5);    // whatever follows it in memory
        return map;
    }
};
struct OSData : OSObject {
    uint64_t value;
    const void *getBytesNoCopy() { return &value; }
    unsigned getLength() { return sizeof(value); }
};
struct OSString : OSObject { const char *getCStringNoCopy() { return ""; } };
struct IORegistryEntry : OSObject {
    OSData table;
    OSObject *getProperty(const char *key) { return std::string(key) == "table" ? &table : nullptr; }
    static const char *getPlane(const char *name) { return name; }
    static IORegistryEntry *fromPath(const char *path, const char *plane) {
        if (strcmp(plane, "IODeviceTree") != 0) return nullptr;
        const auto it = gTree.find(path);
        if (it == gTree.end()) return nullptr;
        auto *entry = new IORegistryEntry;
        entry->table.value = it->second;
        return entry;
    }
};
struct IOPlatformExpert { OSObject *getProperty(const char *) { return nullptr; } };
struct EfiRuntimeServices {
    static inline int LiluVendorGuid;
    static inline bool present = true;
    static EfiRuntimeServices *get(bool) { static EfiRuntimeServices s; return present ? &s : nullptr; }
    void put() {}
    uint64_t getVariable(const char16_t *name, const int *, uint32_t *, uint64_t *size, void *data) {
        const auto it = gVariables.find(name);
        if (it == gVariables.end()) return 14;
        if (it->second.size() > *size) { *size = it->second.size(); return 5; }
        memcpy(data, it->second.data(), it->second.size());
        *size = it->second.size();
        return EFI_SUCCESS;
    }
};
struct AMDRyzenCPUPowerManagement {
    char boardVendor[BASEBOARD_STRING_MAX] {};
    char boardName[BASEBOARD_STRING_MAX] {};
    bool boardInfoValid = false;
    IOPlatformExpert *getPlatform() { return nullptr; }
    static bool readFirmwareBoard(char *vendor, char *name);
    void fetchOEMBaseBoardInfo();
};
#include "firmware_board.inc"

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static const char *const kNew = "/efi/configuration-table/F2FD1544-9794-4A2C-992E-E5BBCF20E394";
static const char *const kOld = "/efi/configuration-table/EB9D2D31-2D88-11D3-9A16-0090273FC14D";
static const char *const kVendor = "ASUSTeK COMPUTER INC.", *const kBoard = "ROG CROSSHAIR VII HERO";

static void structure(std::vector<uint8_t> &table, uint8_t type, std::vector<uint8_t> fields, std::vector<std::string> strings) {
    table.push_back(type);
    table.push_back((uint8_t)(4 + fields.size()));
    table.push_back(0); table.push_back(type);
    table.insert(table.end(), fields.begin(), fields.end());
    for (const auto &s : strings) { table.insert(table.end(), s.begin(), s.end()); table.push_back(0); }
    if (strings.empty()) table.push_back(0);
    table.push_back(0);
}

// The order an AMI firmware uses: BIOS, system, board, ... end.
static std::vector<uint8_t> tables(const std::string &vendor, const std::string &board) {
    std::vector<uint8_t> t;
    structure(t, 0, { 1, 2, 0, 0xF0, 3, 0xFF, 0, 0 }, { "American Megatrends Inc.", "6102", "09/27/2024" });
    structure(t, 1, { 1, 2, 3, 4 }, { "System manufacturer", "System Product Name", "System Version", "System Serial Number" });
    structure(t, 2, { 1, 2, 3, 4, 5, 0x0D }, { vendor, board, "Rev 1.xx", "190449", "Default string" });
    structure(t, 32, { 0, 0, 0 }, {});
    structure(t, 127, {}, {});
    return t;
}

static uint8_t sumOf(const std::vector<uint8_t> &b, size_t from, size_t count) {
    uint8_t s = 0;
    for (size_t i = from; i < from + count; i++) s = (uint8_t)(s + b[i]);
    return s;
}
static void put32(std::vector<uint8_t> &b, size_t at, uint32_t v) { for (int i = 0; i < 4; i++) b[at + i] = (uint8_t)(v >> (8 * i)); }

static std::vector<uint8_t> entry3(uint64_t at, uint32_t length) {
    std::vector<uint8_t> e(24);
    memcpy(e.data(), "_SM3_", 5);
    e[6] = 24; e[7] = 3; e[8] = 3; e[10] = 1;
    put32(e, 12, length); put32(e, 16, (uint32_t)at); put32(e, 20, (uint32_t)(at >> 32));
    e[5] = (uint8_t)-sumOf(e, 0, 24);
    return e;
}
static std::vector<uint8_t> entry2(uint32_t at, uint16_t length) {
    std::vector<uint8_t> e(31);
    memcpy(e.data(), "_SM_", 4);
    memcpy(e.data() + 16, "_DMI_", 5);
    e[5] = 31; e[6] = 2; e[7] = 8;
    e[22] = (uint8_t)length; e[23] = (uint8_t)(length >> 8);
    put32(e, 24, at);
    e[21] = (uint8_t)-sumOf(e, 16, 15);
    e[4] = (uint8_t)-sumOf(e, 0, 31);
    return e;
}

static void machine(const std::vector<uint8_t> &table, bool with3, bool with2) {
    gMemory.clear(); gTree.clear(); gVariables.clear();
    EfiRuntimeServices::present = true;
    gMemory[0xBD7C8000] = table;
    gMemory[0xBD7C6000] = entry3(0xBD7C8000, (uint32_t)table.size());
    gMemory[0xBD7C7000] = entry2(0xBD7C8000, (uint16_t)table.size());
    if (with3) gTree[kNew] = 0xBD7C6000;
    if (with2) gTree[kOld] = 0xBD7C7000;
}

static void expectBoard(bool valid, const char *vendor, const char *board, const char *what) {
    AMDRyzenCPUPowerManagement kext;
    kext.fetchOEMBaseBoardInfo();
    CHECK(kext.boardInfoValid == valid && !strcmp(kext.boardVendor, vendor) && !strcmp(kext.boardName, board),
          "%s: '%s' '%s' (valid %d)", what, kext.boardVendor, kext.boardName, kext.boardInfoValid);
}

static void testBoardBehindOpenCore() {
    machine(tables(kVendor, kBoard), true, true);
    expectBoard(true, kVendor, kBoard, "firmware tables, no variables");
    machine(tables(kVendor, kBoard), false, true);
    expectBoard(true, kVendor, kBoard, "only the older entry point");
    EfiRuntimeServices::present = false;
    expectBoard(true, kVendor, kBoard, "no EFI runtime services");
    machine(tables(kVendor, kBoard), true, true);
    gMemory[0xBD7C6000][9] ^= 1;
    expectBoard(true, kVendor, kBoard, "the new entry point is damaged, the older one is not");
    machine(tables("  ASUSTeK COMPUTER INC. ", "ROG CROSSHAIR VII HERO  "), true, true);
    expectBoard(true, kVendor, kBoard, "spaces around the names");
}

static void testNothingToTrust() {
    const char *v = "Unknown Vendor", *b = "Unknown Platform";
    machine(tables(kVendor, kBoard), false, false);
    expectBoard(false, v, b, "no tables in the device tree");
    machine(tables("Apple Inc.", "Mac-7BA5B2D9E42DDD94"), true, true);
    expectBoard(false, v, b, "OpenCore's own Mac board");
    machine(tables(kVendor, kBoard), true, true);
    gMemory[0xBD7C6000][0] = 'X'; gMemory[0xBD7C7000][24] ^= 0x40;
    expectBoard(false, v, b, "both entry points damaged");
    machine(tables(kVendor, "ROG \xFF\x01"), true, true);
    expectBoard(false, v, b, "a name that is not text");
    machine(tables(kVendor, kBoard), true, true);
    gMemory.erase(0xBD7C8000);
    expectBoard(false, v, b, "the table cannot be mapped");
}

static void testVariables() {
    machine(tables(kVendor, kBoard), true, true);
    gVariables[OC_OEM_VENDOR_VARIABLE_NAME] = kVendor;
    gVariables[OC_OEM_BOARD_VARIABLE_NAME] = "PRIME X470-PRO";      // no final zero
    expectBoard(true, kVendor, "PRIME X470-PRO", "OpenCore's variables come first and end where they end");
    gVariables[OC_OEM_BOARD_VARIABLE_NAME] = std::string("PRIME X470-PRO\0", 15);
    expectBoard(true, kVendor, "PRIME X470-PRO", "with a final zero");
    gVariables.erase(OC_OEM_BOARD_VARIABLE_NAME);
    expectBoard(true, kVendor, kBoard, "one variable alone is not enough");
}

// Every byte of the table and of its entry points changed, and every length
// cut: nothing outside the buffers is touched (the sanitizers watch), and a
// name that comes out is terminated.
static void testDamagedTables() {
    const auto good = tables(kVendor, kBoard);
    char vendor[BASEBOARD_STRING_MAX], name[BASEBOARD_STRING_MAX];
    for (size_t i = 0; i < good.size(); i++) {
        for (int v = 0; v < 256; v++) {
            std::vector<uint8_t> t(good);
            t[i] = (uint8_t)v;
            vendor[0] = name[0] = '\0';
            if (FirmwareBoard::find(t.data(), t.size(), vendor, name, sizeof(name))) {
                gChecks++;
                if (strnlen(vendor, sizeof(vendor)) >= sizeof(vendor) || strnlen(name, sizeof(name)) >= sizeof(name)) gFailures++;
            }
        }
        std::vector<uint8_t> cut(good.begin(), good.begin() + (long)i);
        cut.shrink_to_fit();
        FirmwareBoard::find(cut.data(), cut.size(), vendor, name, sizeof(name));
    }
    char tiny[8];
    CHECK(FirmwareBoard::find(good.data(), good.size(), tiny, name, sizeof(tiny)) && !strcmp(tiny, "ASUSTeK"), "a short buffer: '%s'", tiny);
    for (const auto &entry : { entry3(0xBD7C8000, 4000), entry2(0xBD7C8000, 4000) }) {
        uint64_t at; uint32_t length;
        for (size_t size = 0; size < entry.size(); size++) {
            std::vector<uint8_t> cut(entry.begin(), entry.begin() + (long)size);
            CHECK(!FirmwareBoard::tableAt(cut.data(), cut.size(), at, length), "an entry point of %zu bytes", size);
        }
        CHECK(FirmwareBoard::tableAt(entry.data(), entry.size(), at, length) && at == 0xBD7C8000 && length == 4000, "whole");
    }
    uint64_t at; uint32_t length;
    const auto huge = entry3(0xBD7C8000, 0x7FFFFFFF);
    CHECK(FirmwareBoard::tableAt(huge.data(), huge.size(), at, length) && length == FirmwareBoard::kMAX_TABLE, "the size is bounded");
}

int main() {
    testBoardBehindOpenCore();
    testNothingToTrust();
    testVariables();
    testDamagedTables();
    CHECK(gLiveObjects == 0, "%d objects left behind", gLiveObjects);
    printf("firmware board: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
