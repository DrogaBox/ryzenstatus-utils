//
//  power_test - host checks of jpeg_power.hpp giveBack decisions (no kernel).
//
#include <cstdio>

#include "jpeg_power.hpp"

static int failures;
static void expect(const char* what, bool ok) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what);
  if (!ok) failures++;
}

int main() {
  using jw::GiveBack;
  using jw::giveBack;
  using jw::giveBackClears;

  expect("idle when never created",
         giveBack(false, false, false) == GiveBack::Idle);
  expect("idle ignores accel and deactivate",
         giveBack(false, true, true) == GiveBack::Idle);
  expect("idle does not clear", !giveBackClears(GiveBack::Idle));

  expect("no accelerator clears the stuck flag",
         giveBack(true, false, false) == GiveBack::ClearedNoAccel);
  expect("no accelerator clears even if deactivate would have failed",
         giveBack(true, false, true) == GiveBack::ClearedNoAccel);
  expect("ClearedNoAccel clears", giveBackClears(GiveBack::ClearedNoAccel));

  expect("successful deactivate clears",
         giveBack(true, true, true) == GiveBack::Cleared);
  expect("Cleared clears", giveBackClears(GiveBack::Cleared));

  expect("failed deactivate keeps the flag for retry",
         giveBack(true, true, false) == GiveBack::DeactivateFailed);
  expect("DeactivateFailed does not clear",
         !giveBackClears(GiveBack::DeactivateFailed));

  return failures ? 1 : 0;
}
