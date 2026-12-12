// staletest: two plug-ins in one process (two copies of common/vcnsession.c,
// libstale-a and libstale-b, built from stalelib.c) with a made-up driver and a
// made-up sleep. A session of one that opened before a sleep and is still open
// is seen by the other plug-in (the local notification center), but it no
// longer stops it from opening one: each session rebuilds for itself after a
// sleep (plan B of the sleep fix). Without a sleep both open side by side.
//
// Then the breaker (vcndriver.h): a command of one copy that never finished
// stops new sessions in the other before its driver is called, and a third
// copy (libstale-c), loaded only after the trip as a plug-in loaded later
// would be, finds it tripped too. Each copy keeps the state in its own
// variable: only the notification center joins them.
//
// usage: staletest <libstale-a.dylib> <libstale-b.dylib> <libstale-c.dylib>.
// Exit status 0 = pass.
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "vcndriver.h"

static VcnSleepMark g_now = {.asleepNs = 1000000000ull, .wakeUs = 1};
static void mark(VcnSleepMark* m) { *m = g_now; }

typedef struct {
  void (*setMark)(void (*)(VcnSleepMark*));
  VcnDriverSession* (*open)(char*, size_t);
  void (*close)(VcnDriverSession*);
  int (*live)(void);
  int (*creates)(void);
  void (*trip)(void);
  bool (*tripped)(void);
} Lib;

static bool load(const char* path, Lib* l) {
  void* h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    printf("FAIL cannot load %s: %s\n", path, dlerror());
    return false;
  }
  l->setMark = dlsym(h, "stale_set_mark");
  l->open = dlsym(h, "stale_open");
  l->close = dlsym(h, "stale_close");
  l->live = dlsym(h, "stale_live");
  l->creates = dlsym(h, "stale_creates");
  l->trip = dlsym(h, "stale_trip");
  l->tripped = dlsym(h, "stale_tripped");
  if (!l->setMark || !l->open || !l->close || !l->live || !l->creates ||
      !l->trip || !l->tripped) {
    printf("FAIL %s lacks its functions\n", path);
    return false;
  }
  l->setMark(mark);
  return true;
}

static int failures;
static void expect(const char* what, bool ok) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what);
  if (!ok) failures++;
}

int main(int argc, char** argv) {
  if (argc != 4) {
    fprintf(stderr,
            "usage: staletest <libstale-a.dylib> <libstale-b.dylib> "
            "<libstale-c.dylib>\n");
    return 1;
  }
  Lib a, b;
  if (!load(argv[1], &a) || !load(argv[2], &b)) return 1;
  char err[256] = "";
  VcnDriverSession* sa = a.open(err, sizeof(err));
  VcnDriverSession* sb = b.open(err, sizeof(err));
  expect("without a sleep, both plug-ins open a session", sa && sb);
  if (sb) b.close(sb);
  g_now.asleepNs += 20000000000ull;  // a 20 s sleep
  g_now.wakeUs += 1;
  err[0] = 0;
  sb = b.open(err, sizeof(err));
  printf("     refused: %s\n", err);
  expect(
      "after it, one plug-in's session from before the sleep, still open, no "
      "longer stops the other from opening one",
      sa && sb && b.live() == 1);
  if (sb) b.close(sb);
  VcnDriverSession* sa2 = a.open(err, sizeof(err));
  expect("nor the same plug-in from opening another", sa && sa2);
  if (sa2) a.close(sa2);
  if (sa) a.close(sa);
  expect("its close (without the driver's teardown) frees the accelerator",
         a.live() == 0);
  sb = b.open(err, sizeof(err));
  sa2 = a.open(err, sizeof(err));
  expect("once it is closed, both open sessions again", sb && sa2);
  if (sb) b.close(sb);
  if (sa2) a.close(sa2);
  expect("and close them", a.live() == 0 && b.live() == 0);

  // The breaker. Nothing tripped it so far.
  expect("the breaker is off in both before any stuck command",
         !a.tripped() && !b.tripped());
  sb = b.open(err, sizeof(err));  // open beside the stuck one, in the other
  a.trip();
  expect("a stuck command in one plug-in trips it in the other too",
         a.tripped() && b.tripped());
  int createsB = b.creates();
  err[0] = 0;
  VcnDriverSession* sb2 = b.open(err, sizeof(err));
  printf("     refused: %s\n", err);
  expect(
      "the other plug-in's new session fails before its driver is called, "
      "with the reason",
      !sb2 && b.creates() == createsB && strstr(err, "off in this process"));
  if (sb2) b.close(sb2);
  if (sb) b.close(sb);
  expect("its session already open still closes", b.live() == 0);
  Lib c;
  if (!load(argv[3], &c)) return 1;
  err[0] = 0;
  VcnDriverSession* sc = c.open(err, sizeof(err));
  expect("a plug-in loaded after the trip finds it tripped and opens nothing",
         c.tripped() && !sc && c.creates() == 0);
  if (sc) c.close(sc);
  return failures ? 1 : 0;
}
