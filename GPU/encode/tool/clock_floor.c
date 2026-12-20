// clock_floor.c - optional VCN clock floor (user-space fallback).
#include "clock_floor.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

const cf_chip cfChips[2] = {
    {"Navi 21", 0x73BF, 363, 1400, 317, 1225},
    {"Navi 23", 0x73FF, 690, 1429, 572, 1250},
};

bool cf_is_navi21(uint32_t id) {
  return (id & 0xfff0u) == 0x73a0u || id == 0x73bfu;
}
bool cf_is_navi23(uint32_t id) {
  return (id & 0xfff0u) == 0x73e0u || id == 0x73ffu;
}
const cf_chip* cf_chip_for(uint32_t id) {
  if (cf_is_navi21(id)) return &cfChips[0];
  if (cf_is_navi23(id)) return &cfChips[1];
  return NULL;
}
uint32_t cf_vclk_mhz(uint32_t floor) { return floor / 100u; }
uint32_t cf_dclk_mhz(uint32_t floor) { return floor & 0xffffu; }
bool cf_floor_fits(uint32_t floor, const cf_chip* c) {
  if (!c || !floor) return false;
  uint32_t v = cf_vclk_mhz(floor), d = cf_dclk_mhz(floor);
  return v > c->vclkMinMHz && v <= c->vclkTopMHz && d > c->dclkMinMHz &&
         d <= c->dclkTopMHz;
}
uint32_t cf_floor_for(uint32_t id) {
  const cf_chip* c = cf_chip_for(id);
  return c && cf_floor_fits(CF_DEFAULT_FLOOR, c) ? CF_DEFAULT_FLOOR : 0;
}
bool cf_thermal_ok(int32_t milliC, int32_t maxMilliC) {
  if (maxMilliC <= 0) return false;
  if (milliC <= 0 || milliC > 200000) return false;
  return milliC <= maxMilliC;
}

static cf_header header(uint32_t esc) {
  cf_header h = {16, cfEscBase | esc, 0};
  return h;
}
void cf_build_access(cf_header* out) {
  if (!out) return;
  memset(out, 0, sizeof(*out));
  *out = header(cfEscGpuAccessible);
}
void cf_build_pm(uint32_t clientType, uint32_t contextId, uint64_t handle,
                 uint32_t floor, cf_pm_request* out) {
  (void)contextId;
  if (!out) return;
  memset(out, 0, sizeof(*out));
  out->hdr = header(cfEscPmRequest);
  out->payloadSize = 112;
  out->tag = 0x5c;
  out->contextHandle = handle ? handle : CF_HOLD_HANDLE;
  out->clientType = clientType ? clientType : cfClientVcn0;
  out->requestId = 1;
  out->pmFlags = 1;
  out->minMclk = 40000;
  out->vclkFloor = floor;
  out->dclkFloor = 0;
}
void cf_build_activate(uint32_t clientType, uint32_t contextId, uint64_t handle,
                       bool on, cf_activate* out) {
  if (!out) return;
  memset(out, 0, sizeof(*out));
  out->hdr = header(cfEscActivateClient);
  out->payloadSize = 32;
  out->clientType = clientType ? clientType : cfClientVcn0;
  out->contextId = contextId ? contextId : 1;
  out->activate = on ? 1 : 0;
  out->flags = 0;
  out->contextLow = (uint32_t)handle;
  out->contextHigh = (uint32_t)(handle >> 32);
}
void cf_build_temp(cf_temp_in* out) {
  if (!out) return;
  memset(out, 0, sizeof(*out));
  out->hdr = header(cfEscTemperature);
  out->payloadSize = 8;
  out->controller = 0;
}

cf_status cf_open(const cf_transport* tr, cf_session** out) {
  if (!tr || !tr->call || !out) return cfErrArgs;
  *out = NULL;
  cf_session* s = (cf_session*)calloc(1, sizeof(*s));
  if (!s) return cfErrMemory;
  s->tr = *tr;
  *out = s;
  return cfOk;
}
void cf_close(cf_session* s) {
  if (!s) return;
  if (s->active) (void)cf_release(s);
  if (s->tr.close) s->tr.close(s->tr.ctx);
  free(s);
}

cf_status cf_read_temp(cf_session* s, int32_t* outMilliC) {
  if (!s || !outMilliC) return cfErrArgs;
  cf_temp_in in;
  cf_build_temp(&in);
  cf_temp_out out = {8, 0};
  size_t outLen = sizeof(out);
  int kr = s->tr.call(s->tr.ctx, cfSelPmCommand, &in, sizeof(in), &out, &outLen);
  if (kr == 0 && outLen >= sizeof(out) && out.size == 8 &&
      out.milliC > 0 && out.milliC <= 200000) {
    *outMilliC = out.milliC;
    return cfOk;
  }
  if (s->tr.temp && s->tr.temp(s->tr.ctx, outMilliC) == 0 &&
      *outMilliC > 0 && *outMilliC <= 200000)
    return cfOk;
  return cfErrTemp;
}

cf_status cf_acquire(cf_session* s, uint32_t floor, uint32_t clientType,
                     int32_t maxTempMilliC, cf_pm_result* pmOut) {
  if (!s || !floor) return cfErrArgs;
  const cf_chip* chip = cf_chip_for(s->tr.deviceId);
  if (!chip || !cf_floor_fits(floor, chip)) return cfErrFloor;
  if (clientType != cfClientVcn0 && clientType != cfClientVcn1)
    return cfErrArgs;
  if (maxTempMilliC <= 0) return cfErrArgs;
  int32_t t = 0;
  if (cf_read_temp(s, &t) != cfOk) return cfErrTemp;
  if (!cf_thermal_ok(t, maxTempMilliC)) return cfErrHot;

  // Clear a leftover hold handle from an earlier dead holder, then check the
  // GPU and request the floor.
  (void)cf_release_handle(s, clientType, 1, CF_HOLD_HANDLE);
  cf_header acc;
  cf_build_access(&acc);
  cf_access_out ao;
  memset(&ao, 0, sizeof(ao));
  size_t aoLen = sizeof(ao);
  int kr = s->tr.call(s->tr.ctx, cfSelPmCommand, &acc, sizeof(acc), &ao, &aoLen);
  if (kr != 0) return cfErrIo;
  if (aoLen < sizeof(ao) || !ao.accessible) return cfErrGpu;

  cf_pm_request pm;
  cf_build_pm(clientType, 1, CF_HOLD_HANDLE, floor, &pm);
  cf_pm_result pr;
  memset(&pr, 0, sizeof(pr));
  size_t prLen = sizeof(pr);
  kr = s->tr.call(s->tr.ctx, cfSelPmCommand, &pm, sizeof(pm), &pr, &prLen);
  if (kr != 0) return cfErrIo;
  if (pmOut) *pmOut = pr;
  if (prLen < sizeof(pr) || !pr.valid || pr.result != 0) return cfErrRejected;

  cf_activate act;
  cf_build_activate(clientType, 1, CF_HOLD_HANDLE, true, &act);
  size_t actLen = 0;
  kr = s->tr.call(s->tr.ctx, cfSelPmCommand, &act, sizeof(act), NULL, &actLen);
  if (kr != 0) {
    cf_build_activate(clientType, 1, CF_HOLD_HANDLE, false, &act);
    size_t z = 0;
    (void)s->tr.call(s->tr.ctx, cfSelPmCommand, &act, sizeof(act), NULL, &z);
    return cfErrIo;
  }
  s->active = true;
  s->clientType = clientType;
  s->contextId = 1;
  s->handle = CF_HOLD_HANDLE;
  return cfOk;
}

cf_status cf_release_handle(cf_session* s, uint32_t clientType,
                            uint32_t contextId, uint64_t handle) {
  if (!s || !handle) return cfErrArgs;
  cf_activate deact;
  cf_build_activate(clientType, contextId, handle, false, &deact);
  size_t outLen = 0;
  int kr = s->tr.call(s->tr.ctx, cfSelPmCommand, &deact, sizeof(deact), NULL,
                      &outLen);
  if (s->active && s->handle == handle) {
    s->active = false;
    s->clientType = 0;
    s->contextId = 0;
    s->handle = 0;
  }
  return kr == 0 ? cfOk : cfErrIo;
}
cf_status cf_release(cf_session* s) {
  if (!s) return cfErrArgs;
  if (!s->active) return cfOk;
  return cf_release_handle(s, s->clientType, s->contextId, s->handle);
}

int cf_start_watcher(uint32_t clientType, cf_open_fn openFn, void* openCtx,
                     int* notifyFd) {
  if (!openFn || !notifyFd) return -1;
  int fds[2];
  if (pipe(fds) != 0) return -1;
  fflush(NULL);
  pid_t pid = fork();
  if (pid < 0) {
    close(fds[0]);
    close(fds[1]);
    return -1;
  }
  if (pid == 0) {
    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    signal(SIGHUP, SIG_IGN);
    close(fds[1]);
    char word = 0;
    ssize_t n;
    do n = read(fds[0], &word, 1);
    while (n < 0 && errno == EINTR);
    close(fds[0]);
    if (n == 1 && word == 'R') _exit(0);
    cf_session* s = NULL;
    if (openFn(openCtx, &s) != cfOk || !s) _exit(2);
    cf_status st = cf_release_handle(s, clientType, 1, CF_HOLD_HANDLE);
    cf_close(s);
    _exit(st == cfOk ? 1 : 2);
  }
  close(fds[0]);
  *notifyFd = fds[1];
  return (int)pid;
}
int cf_watcher_done(int pid, int notifyFd) {
  if (notifyFd >= 0) {
    char c = 'R';
    ssize_t r;
    do r = write(notifyFd, &c, 1);
    while (r < 0 && errno == EINTR);
    close(notifyFd);
  }
  if (pid <= 0) return -1;
  int status = 0;
  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
  }
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  return -1;
}

// ---- IOKit transport --------------------------------------------------------

typedef struct {
  io_service_t service;
  io_connect_t shared;
  io_connect_t video;
  uint32_t deviceId;
  char name[128];
} cf_io;

static int io_call(void* ctx, uint32_t selector, const void* in, size_t inLen,
                   void* out, size_t* outLen) {
  cf_io* io = (cf_io*)ctx;
  if (!io || !io->video) return (int)kIOReturnNotOpen;
  size_t cap = outLen ? *outLen : 0;
  kern_return_t kr = IOConnectCallStructMethod(
      io->video, selector, in, inLen, out, outLen ? &cap : NULL);
  if (outLen) *outLen = cap;
  return (int)kr;
}
static int io_temp_fallback(void* ctx, int32_t* outMilliC) {
  cf_io* io = (cf_io*)ctx;
  if (!io || !io->service || !outMilliC) return (int)kIOReturnBadArgument;
  CFTypeRef stats = IORegistryEntryCreateCFProperty(
      io->service, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
  if (!stats) return (int)kIOReturnNotFound;
  int rc = (int)kIOReturnNotFound;
  if (CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
    CFTypeRef v = CFDictionaryGetValue((CFDictionaryRef)stats,
                                       CFSTR("Temperature(C)"));
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) {
      double c = 0;
      if (CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &c)) {
        *outMilliC = (int32_t)(c * 1000.0);
        rc = (int)kIOReturnSuccess;
      }
    }
  }
  CFRelease(stats);
  return rc;
}
static void io_close(void* ctx) {
  cf_io* io = (cf_io*)ctx;
  if (!io) return;
  if (io->video) IOServiceClose(io->video);
  if (io->shared) IOServiceClose(io->shared);
  if (io->service) IOObjectRelease(io->service);
  free(io);
}
static uint32_t read_device_id(io_service_t svc) {
  io_registry_entry_t cur = svc;
  IOObjectRetain(cur);
  uint32_t id = 0;
  for (int depth = 0; depth < 6 && cur; depth++) {
    CFTypeRef p = IORegistryEntryCreateCFProperty(cur, CFSTR("device-id"),
                                                  kCFAllocatorDefault, 0);
    if (p) {
      if (CFGetTypeID(p) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)p) >= 2) {
        const uint8_t* b = CFDataGetBytePtr((CFDataRef)p);
        id = (uint32_t)b[0] | ((uint32_t)b[1] << 8);
      }
      CFRelease(p);
      if (id) break;
    }
    io_registry_entry_t parent = MACH_PORT_NULL;
    kern_return_t kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
    IOObjectRelease(cur);
    if (kr != KERN_SUCCESS) {
      cur = MACH_PORT_NULL;
      break;
    }
    cur = parent;
  }
  if (cur) IOObjectRelease(cur);
  return id;
}
static bool is_amd_accel(io_service_t svc, char* name, size_t nameLen) {
  io_name_t cls;
  if (IOObjectGetClass(svc, cls) != KERN_SUCCESS) return false;
  bool amd = strncmp(cls, "AMDRadeon", 9) == 0;
  if (!amd) {
    CFTypeRef codec = IORegistryEntryCreateCFProperty(
        svc, CFSTR("IOGVACodec"), kCFAllocatorDefault, 0);
    if (codec) {
      if (CFGetTypeID(codec) == CFStringGetTypeID()) {
        char b[64] = {0};
        if (CFStringGetCString((CFStringRef)codec, b, sizeof(b),
                               kCFStringEncodingUTF8) &&
            strncmp(b, "AMD", 3) == 0)
          amd = true;
      }
      CFRelease(codec);
    }
  }
  if (amd && name && nameLen) snprintf(name, nameLen, "%s", cls);
  return amd;
}

cf_status cf_open_iokit(cf_session** out, char* why, size_t whyLen) {
  if (!out) return cfErrArgs;
  *out = NULL;
  if (why && whyLen) why[0] = 0;
  CFMutableDictionaryRef match = IOServiceMatching("IOAccelerator");
  if (!match) return cfErrMemory;
  io_iterator_t it = MACH_PORT_NULL;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS)
    return cfErrIo;
  io_service_t found = MACH_PORT_NULL;
  char name[128] = {0};
  io_service_t svc;
  while ((svc = IOIteratorNext(it)) != MACH_PORT_NULL) {
    if (is_amd_accel(svc, name, sizeof(name))) {
      found = svc;
      break;
    }
    IOObjectRelease(svc);
  }
  IOObjectRelease(it);
  if (!found) {
    if (why && whyLen) snprintf(why, whyLen, "no AMD IOAccelerator");
    return cfErrNoDevice;
  }
  cf_io* io = (cf_io*)calloc(1, sizeof(*io));
  if (!io) {
    IOObjectRelease(found);
    return cfErrMemory;
  }
  io->service = found;
  io->deviceId = read_device_id(found);
  snprintf(io->name, sizeof(io->name), "%s", name);
  kern_return_t kr = IOServiceOpen(found, mach_task_self(), 6, &io->shared);
  if (kr != KERN_SUCCESS) {
    if (why && whyLen) snprintf(why, whyLen, "IOServiceOpen(shared) 0x%x", kr);
    io_close(io);
    return cfErrIo;
  }
  kr = IOServiceOpen(found, mach_task_self(), 3, &io->video);
  if (kr != KERN_SUCCESS) {
    if (why && whyLen) snprintf(why, whyLen, "IOServiceOpen(video) 0x%x", kr);
    io_close(io);
    return cfErrIo;
  }
  kr = IOConnectAddClient(io->video, io->shared);
  if (kr != KERN_SUCCESS) {
    if (why && whyLen) snprintf(why, whyLen, "IOConnectAddClient 0x%x", kr);
    io_close(io);
    return cfErrIo;
  }
  cf_transport tr;
  memset(&tr, 0, sizeof(tr));
  tr.call = io_call;
  tr.temp = io_temp_fallback;
  tr.close = io_close;
  tr.ctx = io;
  tr.deviceId = io->deviceId;
  cf_status st = cf_open(&tr, out);
  if (st != cfOk) {
    io_close(io);
    if (why && whyLen) snprintf(why, whyLen, "out of memory");
  }
  return st;
}
