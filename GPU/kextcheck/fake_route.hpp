//
//  fake_route.hpp - what Lilu's KernelPatcher does to the bytes of a function
//  it routes (routeFunctionInternal and readChain in kern_patcher.cpp), for the
//  host programs. Nothing else of Lilu: the hook is only an address.
//
#pragma once
#include <vector>

#include "code_check.hpp"

namespace fakelilu {

enum class Jump { Short, Slot, Long };
enum class Result { Routed, Panic };

struct Patcher {
  uint8_t* image;  // of the driver, writable
  size_t slot;     // offset of the next free address slot in it

  // The hook `at` leads to, or 0, and how.
  uint64_t chain(const uint8_t* at, Jump* how) const {
    uint64_t to = 0;
    if (at[0] == 0xff && at[1] == 0x25) {
      const uint8_t* p = codecheck::follow(at + 2);
      *how = p == at + 6 ? Jump::Long : Jump::Slot;
      memcpy(&to, p, sizeof(to));
    } else if (at[0] == 0xe9) {
      *how = Jump::Short;
      to = reinterpret_cast<uintptr_t>(codecheck::follow(at + 1));
    }
    return to;
  }
  // `original` is what the new hook will call as the original: the hook that
  // was there, or 0 when that is the driver's own code.
  Result route(size_t function, uint64_t hook, Jump how, uint64_t* original) {
    uint8_t* at = image + function;
    Jump before;
    *original = chain(at, &before);
    if (*original != 0) {
      if (before == Jump::Short || how == Jump::Short) return Result::Panic;
      if (before == Jump::Slot && how != Jump::Slot) return Result::Panic;
    }
    int32_t rel = 0;
    if (how == Jump::Short) {
      rel = static_cast<int32_t>(
          static_cast<int64_t>(hook - reinterpret_cast<uintptr_t>(at + 5)));
      at[0] = 0xe9;
      memcpy(at + 1, &rel, sizeof(rel));
      return Result::Routed;
    }
    at[0] = 0xff;
    at[1] = 0x25;
    uint8_t* to = at + 6;
    if (how == Jump::Slot) {
      to = image + slot;
      slot += sizeof(hook);
      rel = static_cast<int32_t>(to - (at + 6));
    }
    memcpy(at + 2, &rel, sizeof(rel));
    memcpy(to, &hook, sizeof(hook));
    return Result::Routed;
  }
};

}  // namespace fakelilu
