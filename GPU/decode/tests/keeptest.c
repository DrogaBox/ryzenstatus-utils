// keeptest: host checks of common/vcnkeep.h (restore-on-OOM bookkeeping).
#include <stdio.h>
#include <string.h>

#include "vcnkeep.h"

static int failures;
static void expect(const char* what, bool ok) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what);
  if (!ok) failures++;
}

int main(void) {
  void *a = (void*)0x1, *b = (void*)0x2, *c = (void*)0x3;
  void* slots[3] = {a, NULL, b};
  void* hidden = c;
  void* savedSlots[3];
  memcpy(savedSlots, slots, sizeof(savedSlots));
  void* savedHidden = hidden;

  // Pack as rebuild does: collect non-null into old[].
  void* old[4];
  int n = 0;
  for (int i = 0; i < 3; i++)
    if (slots[i]) {
      old[n++] = slots[i];
      slots[i] = NULL;
    }
  if (hidden) {
    old[n++] = hidden;
    hidden = NULL;
  }
  expect("packed three pictures", n == 3);

  bool oom = false;
  void** keep = vcn_keep_alloc(old, n, &oom);
  expect("keep alloc succeeds for a small list", keep != NULL && !oom);
  expect("keep holds the packed pointers",
         keep && keep[0] == a && keep[1] == b && keep[2] == c);
  free(keep);

  // Simulate OOM: restore ownership without drop_later.
  vcn_keep_restore(slots, 3, &hidden, savedSlots, savedHidden);
  expect("restore puts slot 0 back", slots[0] == a);
  expect("restore leaves the empty slot empty", slots[1] == NULL);
  expect("restore puts slot 2 back", slots[2] == b);
  expect("restore puts hidden back", hidden == c);

  oom = true;
  expect("count 0 is not OOM", vcn_keep_alloc(old, 0, &oom) == NULL && !oom);

  return failures ? 1 : 0;
}
