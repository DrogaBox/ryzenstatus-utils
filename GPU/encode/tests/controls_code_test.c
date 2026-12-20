// controls_code_test.c - runs the controls cave code in the test process
// against fake AppleGVAHEVCEncoder images: the property setter accepts the
// three keys, stores the values, and returns the original path for other
// keys; the sub_A532 wrapper adds the intra refresh id 3 configuration only
// when the mode is non-zero and the original request is id 1.
#include "../tool/patches.h"
#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

typedef int (*SetterFn)(void*, void*, void*);
typedef int (*SetupFn)(void*, uint32_t, uint32_t, void*);

static int gCalls;
static uint32_t gIds[4];
static uint32_t gParams[4][8];
static uint32_t* gParamPtr[4];

static int fakeIface(void* ctx, void* list) {
  (void)ctx;
  int count = *(int*)list;
  void* entry = *(void**)((char*)list + 8);
  if (count < 1 || !entry) return -1;
  uint32_t id = *(uint32_t*)((char*)entry + 0x20);
  uint32_t* param = *(uint32_t**)((char*)entry + 0x28);
  if (gCalls < 4) {
    gIds[gCalls] = id;
    gParamPtr[gCalls] = param;
    if (id == 3 && param)
      memcpy(gParams[gCalls], param, 5 * sizeof(uint32_t));
  }
  gCalls++;
  return 0;
}

static int one(const ControlsBuild* b, int idx) {
  static const uint8_t setOrig[6] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57};
  static const uint8_t setTail[10] = {0xB8, 0x78, 0x56, 0x34, 0x12, 0x48,
                                      0x89, 0xEC, 0x5D, 0xC3};
  static const uint8_t setupOrig[8] = {0x55, 0x48, 0x89, 0xe5,
                                       0x48, 0x83, 0xEC, 0x40};
  const size_t total = 0x60000;
  uint8_t* map = mmap(NULL, total, PROT_READ | PROT_WRITE | PROT_EXEC,
                      MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (map == MAP_FAILED) {
    printf("FAIL %d mmap\n", idx);
    return 1;
  }
  memset(map, 0, total);
  uint8_t* img = map;
  uint64_t image = (uint64_t)(uintptr_t)img;
  uint64_t cave = image + 0x50000;
  *(void**)(img + b->gotEqual) = (void*)CFEqual;
  *(void**)(img + b->gotNumGet) = (void*)CFNumberGetValue;
  *(void**)(img + b->gotStrCreate) = (void*)CFStringCreateWithCString;
  memcpy(img + b->setterOff, setOrig, sizeof(setOrig));
  memcpy(img + b->setterOff + 6, setTail, sizeof(setTail));
  memcpy(img + b->setupOff, setupOrig, sizeof(setupOrig));
  uint8_t code[kControlsCodeLen], data[kControlsDataLen];
  if (!controls_make(b, image, cave, code, data)) {
    printf("FAIL %d controls_make\n", idx);
    munmap(map, total);
    return 1;
  }
  memcpy((void*)(uintptr_t)cave, code, sizeof(code));
  memcpy((void*)(uintptr_t)(cave + kControlsDataOff), data, sizeof(data));
  if (mprotect((void*)(uintptr_t)cave, 0x1000, PROT_READ | PROT_EXEC) ||
      mprotect((void*)(uintptr_t)(cave + kControlsDataOff), 0x1000,
               PROT_READ | PROT_WRITE)) {
    printf("FAIL %d mprotect\n", idx);
    munmap(map, total);
    return 1;
  }
  uint8_t js[6] = {0xE9, 0, 0, 0, 0, 0x90};
  int32_t d = (int32_t)(cave - (image + b->setterOff + 5));
  memcpy(js + 1, &d, 4);
  memcpy(img + b->setterOff, js, sizeof(js));
  uint8_t jw[8] = {0xE9, 0, 0, 0, 0, 0x90, 0x90, 0x90};
  int32_t d2 = (int32_t)((cave + kControlsWrapperOff) -
                         (image + b->setupOff + 5));
  memcpy(jw + 1, &d2, 4);
  memcpy(img + b->setupOff, jw, sizeof(jw));

  CFStringRef kb = CFSTR("AverageBitRate");
  CFStringRef other = CFSTR("VCNEncodeFix.Other");
  int v1 = 0x56430000 | (0 << 12) | 1, v2 = 0x56430000 | (1 << 12) | 2,
      v3 = 0x56430000 | (2 << 12) | 3, vn = 20000000, v0 = 0x56430000;
  CFNumberRef n1 = CFNumberCreate(NULL, kCFNumberIntType, &v1);
  CFNumberRef n2 = CFNumberCreate(NULL, kCFNumberIntType, &v2);
  CFNumberRef n3 = CFNumberCreate(NULL, kCFNumberIntType, &v3);
  CFNumberRef nn = CFNumberCreate(NULL, kCFNumberIntType, &vn);
  CFNumberRef n0 = CFNumberCreate(NULL, kCFNumberIntType, &v0);
  SetterFn set = (SetterFn)(uintptr_t)(image + b->setterOff);
  uint32_t* data32 = (uint32_t*)(uintptr_t)(cave + kControlsDataOff);
  if (!n1 || !n2 || !n3 || !nn || !n0) {
    printf("FAIL %d CF setup\n", idx);
    return 1;
  }
  int r = 0;
  r |= set(NULL, (void*)kb, (void*)n1);
  r |= set(NULL, (void*)kb, (void*)n2);
  r |= set(NULL, (void*)kb, (void*)n3);
  if (r != 0 || data32[8] != 1 || data32[9] != 2 || data32[10] != 3) {
    printf("FAIL %d control values %d %u %u %u\n", idx, r, data32[8],
           data32[9], data32[10]);
    return 1;
  }
  if (set(NULL, (void*)kb, (void*)nn) != 0x12345678 || data32[8] != 1 ||
      data32[9] != 2 || data32[10] != 3) {
    printf("FAIL %d normal bitrate path\n", idx);
    return 1;
  }
  if (set(NULL, (void*)other, (void*)n1) != 0x12345678 || data32[8] != 1 ||
      data32[9] != 2 || data32[10] != 3) {
    printf("FAIL %d setter unmatched path\n", idx);
    return 1;
  }

  uint8_t drv[0x200], ctxInfo[0x20], encObj[0x10], iface[0x80];
  memset(drv, 0, sizeof(drv));
  memset(ctxInfo, 0, sizeof(ctxInfo));
  memset(encObj, 0, sizeof(encObj));
  memset(iface, 0, sizeof(iface));
  void* ctxArr[1] = {ctxInfo};
  void* encArr[1] = {encObj};
  *(void**)(drv + 0x150) = ctxArr;
  *(void**)(drv + 0x158) = encArr;
  *(void**)(iface + 0x68) = (void*)fakeIface;
  *(void**)(drv + 8) = iface;
  *(void**)(drv + 0x10) = (void*)0x1234;
  SetupFn setup = (SetupFn)(uintptr_t)(image + b->setupOff);
  gCalls = 0;
  memset(gIds, 0, sizeof(gIds));
  memset(gParams, 0, sizeof(gParams));
  memset(gParamPtr, 0, sizeof(gParamPtr));
  int ret = setup(drv, 0, 1, (void*)0x5678);
  if (ret != 0 || gCalls != 2 || gIds[0] != 1 || gIds[1] != 3 ||
      gParamPtr[0] != (uint32_t*)0x5678 || !gParamPtr[1] ||
      gParams[1][0] != 4096 || gParams[1][1] != 4096 ||
      gParams[1][2] != 1 || gParams[1][3] != 2 || gParams[1][4] != 3) {
    printf("FAIL %d wrapper active calls %d ids %u %u param %u %u %u %u %u\n",
           idx, gCalls, gIds[0], gIds[1], gParams[1][0], gParams[1][1],
           gParams[1][2], gParams[1][3], gParams[1][4]);
    return 1;
  }
  int sr0 = set(NULL, (void*)kb, (void*)n0);
  if (sr0 != 0 || data32[8] != 0 || data32[9] != 2 || data32[10] != 3) {
    printf("FAIL %d mode 0 setter %d %u %u %u\n", idx, sr0, data32[8],
           data32[9], data32[10]);
    return 1;
  }
  gCalls = 0;
  memset(gIds, 0, sizeof(gIds));
  setup(drv, 0, 1, (void*)0x5678);
  if (gCalls != 1 || gIds[0] != 1) {
    printf("FAIL %d wrapper mode 0 calls %d\n", idx, gCalls);
    return 1;
  }
  set(NULL, (void*)kb, (void*)n1);
  gCalls = 0;
  memset(gIds, 0, sizeof(gIds));
  setup(drv, 0, 2, (void*)0x5678);
  if (gCalls != 1 || gIds[0] != 2) {
    printf("FAIL %d wrapper other id calls %d\n", idx, gCalls);
    return 1;
  }
  CFRelease(n0);
  CFRelease(n1);
  CFRelease(n2);
  CFRelease(n3);
  CFRelease(nn);
  munmap(map, total);
  return 0;
}

int main(void) {
  if (controls_build("00000000-0000-0000-0000-000000000000") != NULL ||
      controls_build_at(kControlsBuildCount) != NULL) {
    printf("FAIL table bounds\n");
    return 1;
  }
  int n = 0;
  for (size_t i = 0; controls_build_at(i); i++) {
    const ControlsBuild* b = controls_build_at(i);
    if (controls_build(b->uuid) != b) {
      printf("FAIL build lookup %zu\n", i);
      return 1;
    }
    if (one(b, (int)i)) return 1;
    n++;
  }
  uint8_t code[kControlsCodeLen], data[kControlsDataLen];
  if (controls_make(controls_build_at(0), 0x100000000ULL,
                    0x200000000ULL, code, data)) {
    printf("FAIL far cave accepted\n");
    return 1;
  }
  printf("controls_code_test: %d builds ok\n", n);
  return 0;
}
