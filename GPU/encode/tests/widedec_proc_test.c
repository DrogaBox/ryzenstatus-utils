// widedec_proc_test.c - runs vcnencodefix's own widedec code (do_widedec and the
// watch loop) on processes this test starts: forks of itself that only sleep.
// The driver is in the shared cache, mapped in every process, so the write is
// the one a decoder service gets; nothing here creates a decoder or uses the
// GPU, and no other process is opened. Skipped as root and where the driver is
// not a validated build.
#include <mach/mach.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/types.h>

static kern_return_t own_task_for_pid(mach_port_t self, int pid,
                                      mach_port_t* task);
#define task_for_pid own_task_for_pid
#define main vcnencodefix_main
#include "../tool/vcnencodefix.c"
#undef main
#undef task_for_pid

#include <sys/wait.h>

static int fails;
#define CHECK(cond, what)                          \
  do {                                             \
    if (!(cond)) printf("FAIL: %s\n", what), fails++; \
  } while (0)

enum { kKids = 2 };
static struct {
  pid_t pid;
  task_t task;
} gKid[kKids];
static int gAsked;  // times the watch loop asked for this test's own task

// Only the children are handed out; this process, which has the same path, is
// refused the way SIP refuses a service.
static kern_return_t own_task_for_pid(mach_port_t self, int pid,
                                      mach_port_t* task) {
  for (int i = 0; i < kKids; i++)
    if (gKid[i].pid == pid) {
      *task = gKid[i].task;
      return mach_port_mod_refs(self, *task, MACH_PORT_RIGHT_SEND, 1);
    }
  gAsked++;
  return KERN_FAILURE;
}

typedef struct {
  mach_msg_header_t h;
  mach_msg_body_t body;
  mach_msg_port_descriptor_t task;
} Hello;

// A child that sends its task port here and then sleeps until it is killed. It
// finds this process through its bootstrap port, which a fork inherits.
static bool start_kid(int i) {
  mach_port_t port = MACH_PORT_NULL, launchd = MACH_PORT_NULL;
  if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) ||
      mach_port_insert_right(mach_task_self(), port, port,
                             MACH_MSG_TYPE_MAKE_SEND) ||
      task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &launchd) ||
      task_set_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, port))
    return false;
  pid_t parent = getpid(), pid = fork();
  if (pid != 0)
    task_set_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, launchd);
  if (pid < 0) return false;
  if (pid == 0) {
    signal(SIGTERM, SIG_DFL);
    mach_port_t to = MACH_PORT_NULL;
    if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &to))
      _exit(1);
    Hello m = {.h = {.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) |
                                  MACH_MSGH_BITS_COMPLEX,
                     .msgh_size = sizeof(m),
                     .msgh_remote_port = to},
               .body = {.msgh_descriptor_count = 1},
               .task = {.name = mach_task_self(),
                        .disposition = MACH_MSG_TYPE_COPY_SEND,
                        .type = MACH_MSG_PORT_DESCRIPTOR}};
    if (mach_msg(&m.h, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(m), 0,
                 MACH_PORT_NULL, 2000, MACH_PORT_NULL))
      _exit(1);
    for (int s = 0; s < 60 && getppid() == parent; s++) sleep(1);
    _exit(0);
  }
  struct {
    Hello m;
    uint8_t trailer[256];
  } in = {0};
  kern_return_t kr = mach_msg(&in.m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                              sizeof(in), port, 5000, MACH_PORT_NULL);
  mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
  if (kr != KERN_SUCCESS) {
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
    return false;
  }
  gKid[i].task = in.m.task.name;
  gKid[i].pid = pid;
  return true;
}
static void stop_kid(int i) {
  if (!gKid[i].pid) return;
  kill(gKid[i].pid, SIGKILL);
  waitpid(gKid[i].pid, NULL, 0);
  gKid[i].pid = 0;
}

// The driver's whole __text in a task, compared with this process's copy with
// the two writes applied (or not).
static bool text_is(task_t task, bool patched) {
  char uuidStr[40];
  uint64_t slide = 0, addr = cache_image(kPresetImage, uuidStr, &slide);
  const struct section_64* text = macho_text((const void*)addr, 65536, NULL);
  uint8_t *want = malloc(text->size), *have = malloc(text->size);
  bool same = false;
  const uint64_t at = text->addr + slide;
  if (want && have && rd(task, at, have, text->size)) {
    memcpy(want, (const void*)at, text->size);
    if (patched) {
      memcpy(want + (gWidedec.capSite - at) + kWidedecCapOff, kWidedecCapRepl,
             kWidedecCapLen);
      memcpy(want + (gWidedec.dpbSite - at) + kWidedecDpbOff, kWidedecDpbRepl,
             kWidedecDpbLen);
    }
    same = !memcmp(want, have, text->size);
  }
  free(want);
  free(have);
  return same;
}

static void on_alarm(int s) {
  (void)s;
  kill(getpid(), SIGTERM);
}
static void on_second_kid(int s) {
  (void)s;
  if (!start_kid(1)) fails++;
  signal(SIGALRM, on_alarm);
  alarm(4);
}

int main(void) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (geteuid() == 0) {
    printf("widedec_proc_test: skipped (root)\n");
    return 0;
  }
  setup(false, kPresetSpeed, false, false, false, false, false);
  setup_widedec(true);
  if (!gWidedec.available) {
    printf("widedec_proc_test: skipped (%s)\n", gWidedec.reason);
    return 0;
  }
  if (!start_kid(0)) {
    printf("widedec_proc_test: skipped (a child's task port did not arrive)\n");
    return 0;
  }
  task_t t = gKid[0].task;
  char msg[300];
  CHECK(widedec_state(t) == kOriginal && text_is(t, false), "original at first");
  CHECK(do_widedec(t, false, msg, sizeof(msg)) == 0, msg);
  CHECK(widedec_state(t) == kPatched && text_is(t, true),
        "only the two sites change");
  CHECK(widedec_state(mach_task_self()) == kOriginal,
        "this process keeps Apple's bytes");
  CHECK(do_widedec(t, false, msg, sizeof(msg)) == 0 && strstr(msg, "already"),
        "a second patch does nothing");
  CHECK(do_widedec(t, true, msg, sizeof(msg)) == 0, msg);
  CHECK(widedec_state(t) == kOriginal && text_is(t, false),
        "undone, every byte is Apple's");
  CHECK(do_widedec(t, true, msg, sizeof(msg)) == 0 && strstr(msg, "already"),
        "a second undo does nothing");
  // only the width check lifted, as another tool leaves it: completed
  CHECK(poke(t, gWidedec.capSite + kWidedecCapOff, kWidedecCapRepl,
             kWidedecCapLen, false) == KERN_SUCCESS &&
            widedec_state(t) == kPartial,
        "half of it is reported as such");
  CHECK(do_widedec(t, false, msg, sizeof(msg)) == 0 && text_is(t, true),
        "half of it is completed");
  CHECK(do_widedec(t, true, msg, sizeof(msg)) == 0 && text_is(t, false),
        "and undone");
  // another byte in a find: nothing is written
  const uint8_t odd = 0x90;
  CHECK(poke(t, gWidedec.dpbSite, &odd, 1, false) == KERN_SUCCESS &&
            do_widedec(t, false, msg, sizeof(msg)) == -1 &&
            strstr(msg, "left alone"),
        "unexpected bytes are left alone");
  uint8_t cap[kWidedecCapFindLen];
  CHECK(rd(t, gWidedec.capSite, cap, sizeof(cap)) &&
            !memcmp(cap, gWidedec.build->capFind, sizeof(cap)),
        "the width check is not lifted then");
  CHECK(poke(t, gWidedec.dpbSite, gWidedec.build->dpbFind, 1, false) ==
            KERN_SUCCESS,
        "byte put back");

  // The watch loop, with this test's path in place of the decoder service's:
  // one child is already running, the other starts a second later.
  static char self[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidpath(getpid(), self, sizeof(self)) > 0) {
    kDecoderPath = self;
    signal(SIGALRM, on_second_kid);
    alarm(1);
    CHECK(cmd_watch(250) == 0, "watch ends on SIGTERM");
    alarm(0);
    CHECK(text_is(gKid[0].task, true), "watch patches a running service");
    CHECK(gKid[1].pid && text_is(gKid[1].task, true),
          "watch patches a new service");
    CHECK(gAsked == 1, "a refused process is asked for once");
  }
  for (int i = 0; i < kKids; i++) stop_kid(i);
  printf("widedec_proc_test: %d failures\n", fails);
  return fails ? 1 : 0;
}
