// What the Super I/O drivers use of IOKit, for the user-space tests.
#pragma once
#include <stdint.h>
#include <stddef.h>
void IOLog(const char *format, ...) __attribute__((format(printf, 1, 2)));
void IODelay(unsigned microseconds);
void IOSleep(unsigned milliseconds);
