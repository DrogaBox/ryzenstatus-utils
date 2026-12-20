// clock_floor_test.c - host-only checks for the optional user-space clock
// floor: card tables, wire packets, thermal guard, off-by-default behavior,
// and the death watcher. It uses a mock transport and sends nothing to a GPU.
#include <assert.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "../tool/clock_floor.h"

typedef struct {
  int calls;
  int failAt;
  bool accessible;
  uint32_t pmResult;
  bool hasTemp;
  int32_t temp;
  uint32_t lastEsc[16];
  cf_pm_request lastPm;
  cf_activate acts[8];
  int actCount;
  int handleWrites;
  int handleFd;
} Mock;

static int mock_call_no_temp_assert(void* ctx, uint32_t selector, const void* in,
                                    size_t inLen, void* out, size_t* outLen) {
  Mock* m = (Mock*)ctx;
  assert(selector == cfSelPmCommand);
  const cf_header* h = (const cf_header*)in;
  if (h->code == (cfEscBase | cfEscTemperature)) {
    assert(inLen == sizeof(cf_temp_in));
    if (!m->hasTemp) return -1;
    assert(out && outLen && *outLen >= sizeof(cf_temp_out));
    cf_temp_out* t = (cf_temp_out*)out;
    t->size = 8;
    t->milliC = m->temp;
    *outLen = sizeof(*t);
    return 0;
  }
  // Delegate without the temperature assert.
  if (h->code == (cfEscBase | cfEscGpuAccessible)) {
    assert(inLen == sizeof(cf_header));
    cf_access_out* a = (cf_access_out*)out;
    a->size = sizeof(*a);
    a->accessible = m->accessible ? 1 : 0;
    a->reserved = 0;
    *outLen = sizeof(*a);
    m->calls++;
    return 0;
  }
  if (h->code == (cfEscBase | cfEscPmRequest)) {
    memcpy(&m->lastPm, in, sizeof(m->lastPm));
    cf_pm_result* r = (cf_pm_result*)out;
    memset(r, 0, sizeof(*r));
    r->size = sizeof(*r);
    r->valid = 1;
    r->resultSize = 56;
    r->result = m->pmResult;
    *outLen = sizeof(*r);
    m->calls++;
    return 0;
  }
  if (h->code == (cfEscBase | cfEscActivateClient)) {
    if (m->actCount < 8) memcpy(&m->acts[m->actCount++], in, sizeof(cf_activate));
    *outLen = 0;
    m->calls++;
    if (m->acts[m->actCount - 1].activate == 0 && m->handleFd >= 0) {
      char c = 'D';
      (void)!write(m->handleFd, &c, 1);
    }
    return 0;
  }
  return -2;
}
static int mock_fallback_temp(void* ctx, int32_t* out) {
  Mock* m = (Mock*)ctx;
  if (!m->hasTemp) return -1;
  *out = m->temp;
  return 0;
}
static void mock_close(void* ctx) { (void)ctx; }

static cf_session* session_for(Mock* m, uint32_t dev) {
  m->handleFd = -1;
  cf_transport t;
  memset(&t, 0, sizeof(t));
  t.call = mock_call_no_temp_assert;
  t.temp = mock_fallback_temp;
  t.close = mock_close;
  t.ctx = m;
  t.deviceId = dev;
  cf_session* s = NULL;
  assert(cf_open(&t, &s) == cfOk && s);
  return s;
}

static void test_tables_and_packets(void) {
  assert(cf_floor_for(0x73bf) == CF_DEFAULT_FLOOR);
  assert(cf_floor_for(0x73a5) == CF_DEFAULT_FLOOR);
  assert(cf_floor_for(0x73ff) == CF_DEFAULT_FLOOR);
  assert(cf_floor_for(0x73ef) == CF_DEFAULT_FLOOR);
  // Navi 22, Navi 33 and Navi 10 are not in the table.
  assert(cf_floor_for(0x73df) == 0);
  assert(cf_floor_for(0x73f0) == 0);
  assert(cf_floor_for(0x731f) == 0);
  assert(cf_chip_for(0x73c3) == NULL);
  const cf_chip* n21 = cf_chip_for(0x73bf);
  const cf_chip* n23 = cf_chip_for(0x73e0);
  assert(n21 && n23 && n21 != n23);
  assert(n21->vclkTopMHz == 1400 && n21->dclkTopMHz == 1225);
  assert(n23->vclkTopMHz == 1429 && n23->dclkTopMHz == 1250);
  assert(cf_vclk_mhz(CF_DEFAULT_FLOOR) == 1322);
  assert(cf_dclk_mhz(CF_DEFAULT_FLOOR) == 1225);
  assert(cf_floor_fits(CF_DEFAULT_FLOOR, n21));
  assert(cf_floor_fits(CF_DEFAULT_FLOOR, n23));
  assert(!cf_floor_fits(CF_DEFAULT_FLOOR, &(cf_chip){"x", 0, 100, 1267, 100, 1086}));

  cf_header h;
  cf_build_access(&h);
  assert(h.size == 16 && h.code == (cfEscBase | cfEscGpuAccessible) && h.reserved == 0);
  cf_pm_request pm;
  cf_build_pm(cfClientVcn1, 1, CF_HOLD_HANDLE, CF_DEFAULT_FLOOR, &pm);
  assert(pm.hdr.code == (cfEscBase | cfEscPmRequest));
  assert(pm.payloadSize == 112 && pm.tag == 0x5c);
  assert(pm.contextHandle == CF_HOLD_HANDLE);
  assert(pm.clientType == cfClientVcn1);
  assert(pm.requestId == 1 && pm.pmFlags == 1 && pm.minMclk == 40000);
  assert(pm.vclkFloor == CF_DEFAULT_FLOOR && pm.dclkFloor == 0);
  assert(((uint8_t*)&pm)[32] == cfClientVcn1);  // clientType byte offset
  cf_activate a;
  cf_build_activate(cfClientVcn0, 7, CF_HOLD_HANDLE, true, &a);
  assert(a.hdr.code == (cfEscBase | cfEscActivateClient));
  assert(a.payloadSize == 32 && a.clientType == cfClientVcn0 && a.contextId == 7);
  assert(a.activate == 1 && a.flags == 0);
  assert(((uint64_t)a.contextHigh << 32 | a.contextLow) == CF_HOLD_HANDLE);
  cf_build_activate(cfClientVcn0, 7, CF_HOLD_HANDLE, false, &a);
  assert(a.activate == 0);
  cf_temp_in ti;
  cf_build_temp(&ti);
  assert(ti.hdr.code == (cfEscBase | cfEscTemperature));
  assert(ti.payloadSize == 8 && ti.controller == 0);
}

static void test_thermal_and_sequence(void) {
  assert(cf_thermal_ok(84000, CF_DEFAULT_MAX_TEMP_MC));
  assert(!cf_thermal_ok(86000, CF_DEFAULT_MAX_TEMP_MC));
  assert(!cf_thermal_ok(0, CF_DEFAULT_MAX_TEMP_MC));
  assert(!cf_thermal_ok(-1, CF_DEFAULT_MAX_TEMP_MC));
  assert(!cf_thermal_ok(50000, 0));
  assert(!cf_thermal_ok(200001, CF_DEFAULT_MAX_TEMP_MC));

  // Unknown card: refused before any call.
  Mock m;
  memset(&m, 0, sizeof(m));
  m.accessible = true;
  m.hasTemp = true;
  m.temp = 50000;
  cf_session* s = session_for(&m, 0x73df);
  cf_pm_result pr;
  assert(cf_acquire(s, CF_DEFAULT_FLOOR, cfClientVcn0, CF_DEFAULT_MAX_TEMP_MC, &pr) == cfErrFloor);
  assert(m.calls == 0);
  cf_close(s);

  // Missing temperature: refused, no PM request.
  memset(&m, 0, sizeof(m));
  m.accessible = true;
  s = session_for(&m, 0x73bf);
  assert(cf_acquire(s, CF_DEFAULT_FLOOR, cfClientVcn0, CF_DEFAULT_MAX_TEMP_MC, &pr) == cfErrTemp);
  assert(m.calls == 0);
  cf_close(s);

  // Too hot: refused, no PM request.
  memset(&m, 0, sizeof(m));
  m.accessible = true;
  m.hasTemp = true;
  m.temp = 90000;
  s = session_for(&m, 0x73bf);
  assert(cf_acquire(s, CF_DEFAULT_FLOOR, cfClientVcn0, CF_DEFAULT_MAX_TEMP_MC, &pr) == cfErrHot);
  assert(m.calls == 0);
  cf_close(s);

  // Good path: leftover deactivate, access, PM request, activate(1), then
  // release with activate(0).
  memset(&m, 0, sizeof(m));
  m.accessible = true;
  m.hasTemp = true;
  m.temp = 50000;
  s = session_for(&m, 0x73ff);
  assert(cf_acquire(s, CF_DEFAULT_FLOOR, cfClientVcn0, CF_DEFAULT_MAX_TEMP_MC, &pr) == cfOk);
  assert(s->active);
  assert(m.lastPm.clientType == cfClientVcn0);
  assert(m.lastPm.contextHandle == CF_HOLD_HANDLE);
  assert(m.lastPm.vclkFloor == CF_DEFAULT_FLOOR);
  assert(m.actCount >= 1);
  assert(m.acts[m.actCount - 1].activate == 1);
  uint32_t floorWasSet = m.lastPm.vclkFloor;
  assert(floorWasSet == CF_DEFAULT_FLOOR);
  cf_close(s);
  assert(m.acts[m.actCount - 1].activate == 0);
  assert(((uint64_t)m.acts[m.actCount - 1].contextHigh << 32 |
          m.acts[m.actCount - 1].contextLow) == CF_HOLD_HANDLE);

  // GPU inaccessible: stops after access check.
  memset(&m, 0, sizeof(m));
  m.accessible = false;
  m.hasTemp = true;
  m.temp = 50000;
  s = session_for(&m, 0x73bf);
  assert(cf_acquire(s, CF_DEFAULT_FLOOR, cfClientVcn0, CF_DEFAULT_MAX_TEMP_MC, &pr) == cfErrGpu);
  assert(!s->active);
  cf_close(s);

  // PowerPlay rejects the request: no activate.
  memset(&m, 0, sizeof(m));
  m.accessible = true;
  m.hasTemp = true;
  m.temp = 50000;
  m.pmResult = 5;
  s = session_for(&m, 0x73bf);
  assert(cf_acquire(s, CF_DEFAULT_FLOOR, cfClientVcn0, CF_DEFAULT_MAX_TEMP_MC, &pr) == cfErrRejected);
  assert(!s->active);
  cf_close(s);
}

// The watcher runs in a child. A mock session in that child reports the
// deactivate through a pipe, so the parent can see that the release happened.
typedef struct {
  int reportFd;
  uint32_t lastClientType;
} WatchCtx;

static cf_status watch_open(void* ctx, cf_session** out) {
  WatchCtx* w = (WatchCtx*)ctx;
  cf_transport t;
  memset(&t, 0, sizeof(t));
  Mock* m = (Mock*)calloc(1, sizeof(*m));
  assert(m);
  m->accessible = true;
  m->hasTemp = true;
  m->temp = 50000;
  m->handleFd = w->reportFd;
  t.call = mock_call_no_temp_assert;
  t.temp = mock_fallback_temp;
  t.close = mock_close;
  t.ctx = m;
  t.deviceId = 0x73bf;
  cf_status st = cf_open(&t, out);
  if (st == cfOk) (*out)->active = false;
  return st;
}

int main(void) {
  test_tables_and_packets();
  test_thermal_and_sequence();

  // Normal notification: watcher exits 0 and sends no release.
  WatchCtx w;
  int rp[2];
  assert(pipe(rp) == 0);
  w.reportFd = rp[1];
  int notify = -1;
  int pid = cf_start_watcher(cfClientVcn0, watch_open, &w, &notify);
  assert(pid > 0 && notify >= 0);
  int st = cf_watcher_done(pid, notify);
  assert(st == 0);
  close(rp[0]);
  close(rp[1]);

  // Holder "dies": close the pipe without 'R'. The watcher must open a
  // session and send one deactivate for CF_HOLD_HANDLE, then exit 1.
  assert(pipe(rp) == 0);
  w.reportFd = rp[1];
  notify = -1;
  pid = cf_start_watcher(cfClientVcn1, watch_open, &w, &notify);
  assert(pid > 0 && notify >= 0);
  close(notify);
  close(rp[1]);
  char c = 0;
  ssize_t n = read(rp[0], &c, 1);
  assert(n == 1 && c == 'D');
  close(rp[0]);
  int ws = 0;
  assert(waitpid(pid, &ws, 0) == pid);
  assert(WIFEXITED(ws) && WEXITSTATUS(ws) == 1);

  printf("clock_floor_test: all pass\n");
  return 0;
}
