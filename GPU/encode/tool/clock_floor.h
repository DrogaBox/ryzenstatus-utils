// clock_floor.h - optional VCN clock floor through the video user client.
//
// This is the user-space fallback for VCNEncodeFloor.kext: it opens an
// AMDRadeonX6000 accelerator with a shared client (type 6) and a video context
// (type 3), binds them with IOConnectAddClient, and sends PowerPlay escapes
// through selector 258 (sendPMCommand). It is never enabled by default: only
// the explicit `vcnencodefix clock-floor` command calls it.
//
// Safety:
//   - only Navi 21 and Navi 23, with separate clock tables;
//   - the floor must fit the card's VCLK and DCLK level table;
//   - temperature must be readable and at or below the limit before and while
//     the floor is held;
//   - a watcher child deactivates the fixed hold handle when the holder dies.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
  cfSelPmCommand = 258,
  cfEscBase = 0x00C00000,
  cfEscGpuAccessible = 0x2A,
  cfEscActivateClient = 0x34,
  cfEscPmRequest = 0x53,
  cfEscTemperature = 0x10,
  cfClientVcn0 = 28,
  cfClientVcn1 = 33
};
#define CF_HOLD_HANDLE 0x56434E50484F4C44ULL  /* "VCNPHOLD" */
#define CF_DEFAULT_FLOOR 132297u /* VCLK 1322 MHz, DCLK 1225 MHz */
#define CF_DEFAULT_MAX_TEMP_MC 85000 /* 85 C */

typedef struct {
  uint32_t size;      // 16
  uint32_t code;      // cfEscBase | escape number
  uint64_t reserved;  // 0
} cf_header;

typedef struct {
  uint32_t size;        // 12
  uint32_t accessible;  // non-zero when the GPU is up
  uint32_t reserved;
} cf_access_out;

typedef struct {
  cf_header hdr;           // +0x00
  uint32_t payloadSize;    // +0x10: 112
  uint32_t tag;            // +0x14: 0x5c
  uint64_t contextHandle;  // +0x18
  uint32_t clientType;     // +0x20: 28 or 33
  uint32_t requestId;      // +0x24: 1
  uint32_t pmFlags;        // +0x28: 1
  uint32_t reserved0[2];   // +0x2c
  uint32_t minMclk;        // +0x34: 10 kHz units
  uint32_t reserved1[5];   // +0x38
  uint32_t vclkFloor;      // +0x4c: 10 kHz units
  uint32_t reserved2;      // +0x50
  uint32_t dclkFloor;      // +0x54: 10 kHz units
  uint32_t reserved3[10];  // +0x58..0x7f
} cf_pm_request;

typedef struct {
  uint32_t size;         // 72
  uint32_t valid;        // non-zero when populated
  uint32_t reserved;
  uint32_t resultSize;   // 56
  uint32_t result;       // 0 on PowerPlay success
  uint32_t words[13];
} cf_pm_result;

typedef struct {
  cf_header hdr;       // +0x00
  uint32_t payloadSize;// +0x10: 32
  uint32_t clientType; // +0x14
  uint32_t contextId;  // +0x18
  uint32_t activate;   // +0x1c: 1 = on, 0 = off
  uint32_t flags;      // +0x20: 0 frees the client on deactivate
  uint32_t contextLow; // +0x24
  uint32_t contextHigh;// +0x28
  uint32_t pad;        // +0x2c
} cf_activate;

typedef struct {
  cf_header hdr;       // +0x00
  uint32_t payloadSize;// +0x10: 8
  uint32_t controller; // +0x14: 0
} cf_temp_in;

typedef struct {
  uint32_t size;      // 8
  int32_t milliC;     // millidegrees Celsius
} cf_temp_out;

_Static_assert(sizeof(cf_header) == 16, "header");
_Static_assert(sizeof(cf_access_out) == 12, "access output");
_Static_assert(sizeof(cf_pm_request) == 128, "PM request");
_Static_assert(sizeof(cf_pm_result) == 72, "PM result");
_Static_assert(sizeof(cf_activate) == 48, "activate");
_Static_assert(sizeof(cf_temp_in) == 24, "temperature request");
_Static_assert(sizeof(cf_temp_out) == 8, "temperature result");
_Static_assert(__builtin_offsetof(cf_pm_request, clientType) == 32,
               "clientType offset");
_Static_assert(__builtin_offsetof(cf_pm_request, minMclk) == 52,
               "minMclk offset");
_Static_assert(__builtin_offsetof(cf_pm_request, vclkFloor) == 76,
               "vclkFloor offset");
_Static_assert(__builtin_offsetof(cf_pm_request, dclkFloor) == 84,
               "dclkFloor offset");

typedef enum {
  cfOk = 0,
  cfErrArgs = -1,
  cfErrNoDevice = -2,
  cfErrIo = -3,
  cfErrFloor = -4,
  cfErrGpu = -5,
  cfErrRejected = -6,
  cfErrHot = -7,
  cfErrTemp = -8,
  cfErrMemory = -9
} cf_status;

typedef int (*cf_call_fn)(void* ctx, uint32_t selector, const void* in,
                          size_t inLen, void* out, size_t* outLen);
typedef int (*cf_temp_fn)(void* ctx, int32_t* outMilliC);
typedef void (*cf_close_fn)(void* ctx);

typedef struct {
  cf_call_fn call;
  cf_temp_fn temp;
  cf_close_fn close;
  void* ctx;
  uint32_t deviceId;
} cf_transport;

typedef struct cf_session {
  cf_transport tr;
  bool active;
  uint32_t clientType;
  uint32_t contextId;
  uint64_t handle;
} cf_session;

typedef struct {
  const char* name;
  uint32_t deviceId;  // representative device id for the family rule
  uint16_t vclkMinMHz, vclkTopMHz;
  uint16_t dclkMinMHz, dclkTopMHz;
} cf_chip;

// The two card tables from the Linux PowerPlay / VCNEncodeFloor data.
extern const cf_chip cfChips[2];
bool cf_is_navi21(uint32_t deviceId);
bool cf_is_navi23(uint32_t deviceId);
const cf_chip* cf_chip_for(uint32_t deviceId);
bool cf_floor_fits(uint32_t floor, const cf_chip* chip);
uint32_t cf_floor_for(uint32_t deviceId);

uint32_t cf_vclk_mhz(uint32_t floor);
uint32_t cf_dclk_mhz(uint32_t floor);
bool cf_thermal_ok(int32_t milliC, int32_t maxMilliC);

void cf_build_access(cf_header* out);
void cf_build_pm(uint32_t clientType, uint32_t contextId, uint64_t handle,
                 uint32_t floor, cf_pm_request* out);
void cf_build_activate(uint32_t clientType, uint32_t contextId, uint64_t handle,
                       bool on, cf_activate* out);
void cf_build_temp(cf_temp_in* out);

cf_status cf_open(const cf_transport* tr, cf_session** out);
void cf_close(cf_session* s);
cf_status cf_read_temp(cf_session* s, int32_t* outMilliC);
cf_status cf_acquire(cf_session* s, uint32_t floor, uint32_t clientType,
                     int32_t maxTempMilliC, cf_pm_result* pmOut);
cf_status cf_release(cf_session* s);
cf_status cf_release_handle(cf_session* s, uint32_t clientType,
                            uint32_t contextId, uint64_t handle);

// Watcher process: waits on a pipe; EOF without 'R' means the holder died, so
// it opens its own session and deactivates CF_HOLD_HANDLE. Returns child pid
// and the pipe write end, or -1. Exit status: 0 told, 1 released, 2 failed.
typedef cf_status (*cf_open_fn)(void* ctx, cf_session** out);
int cf_start_watcher(uint32_t clientType, cf_open_fn openFn, void* openCtx,
                     int* notifyFd);
int cf_watcher_done(int pid, int notifyFd);

// Real IOKit implementation; tests never call it.
cf_status cf_open_iokit(cf_session** out, char* why, size_t whyLen);
