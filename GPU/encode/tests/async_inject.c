// async_inject.c - runs vcnencodefix's own wide and async code (do_wide,
// do_async, async_state) inside vtenc, on vtenc's own task, with the HEVC
// encoder plug-in loaded in vtenc instead of VTEncoderXPCService. Uses the
// GPU, so build.sh builds it and does not run it. By hand, from GPU/encode:
//   DYLD_INSERT_LIBRARIES=$PWD/build/obj/async_inject.dylib VCN_ASYNC=1 \
//     build/vtenc encode --size 3840x2160 --frames 600 --pace 0 --out a.mp4
// and the same with VCN_ASYNC=0; both files must be identical (ffmpeg -f md5).
// VTEncodeServer = never makes VideoToolbox run the encoder in this process.
// The wide patch is always applied (a frame wider than 4096 hangs the GPU
// without it); if it fails the process exits before any frame. The task is
// not suspended for the writes (it would suspend this thread too): the patch
// runs from dyld's add-image callback, before the plug-in's first call.
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>

static kern_return_t self_suspend(task_t t);
static kern_return_t self_resume(task_t t);
#define task_suspend(t) self_suspend(t)
#define task_resume(t) self_resume(t)
#define main vcnencodefix_main
#include "../tool/vcnencodefix.c"
#undef main
#undef task_suspend
#undef task_resume

static kern_return_t self_suspend(task_t t) {
  return t == mach_task_self() ? KERN_SUCCESS : task_suspend(t);
}
static kern_return_t self_resume(task_t t) {
  return t == mach_task_self() ? KERN_SUCCESS : task_resume(t);
}

static CFPropertyListRef copy_pref(CFStringRef key, CFStringRef app) {
  if (key && CFEqual(key, CFSTR("VTEncodeServer")))
    return CFRetain(CFSTR("never"));
  return CFPreferencesCopyAppValue(key, app);
}
__attribute__((used)) static const struct {
  const void* repl;
  const void* orig;
} interposers[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void*)copy_pref, (const void*)CFPreferencesCopyAppValue}};

static void on_add(const struct mach_header* mh, intptr_t slide) {
  (void)slide;
  Dl_info info;
  if (!dladdr(mh, &info) || !info.dli_fname ||
      strcmp(info.dli_fname, kWideImage) != 0)
    return;
  const char* want = getenv("VCN_ASYNC");
  bool async = want && !strcmp(want, "1");
  setup(false, kPresetSpeed, true, async, false, false, false);
  char msg[300];
  task_t self = mach_task_self();
  if (!gWide.available || do_wide(self, false, msg, sizeof(msg)) != 0) {
    fprintf(stderr, "async_inject: wide: %s, exiting before any frame\n",
            gWide.available ? msg : gWide.reason);
    _exit(3);
  }
  fprintf(stderr, "async_inject: %s\n", msg);
  if (!async) {
    fprintf(stderr, "async_inject: async off\n");
    return;
  }
  if (!gAsync.available) {
    fprintf(stderr, "async_inject: async unavailable: %s\n", gAsync.reason);
    _exit(3);
  }
  int r = do_async(self, false, msg, sizeof(msg));
  uint64_t cave;
  State st = async_state(self, wide_base(self, NULL), &cave);
  fprintf(stderr, "async_inject: %s (state %s)\n", msg, state_str(st));
  if (r != 0 || st != kPatched) _exit(3);
  r = do_async(self, false, msg, sizeof(msg));  // a second time: no change
  fprintf(stderr, "async_inject: again: %s\n", msg);
  if (r != 0) _exit(3);
}

__attribute__((constructor)) static void init(void) {
  _dyld_register_func_for_add_image(on_add);
}
