//
//  code_find.hpp - code_check.hpp inside a Lilu plug-in: finds the functions of
//  a table in a driver that just loaded and checks them. Include it after
//  Lilu's kern_patcher.hpp.
//
#pragma once
#include "code_check.hpp"

namespace codecheck {

// Fills found[] with the address of every function of the table: by symbol, or
// by their code when the library has no symbols (*stripped, macOS 14), which
// Lilu then has to route by address. Anything but an ok() answer means: leave
// this driver alone.
inline Fault find(KernelPatcher& patcher, size_t index,
                  mach_vm_address_t address, size_t size, const Table& t,
                  const uint8_t** found, bool* stripped) {
  const Range image{reinterpret_cast<const uint8_t*>(address), size};
  *stripped = false;
  for (size_t i = 0; i < t.count; i++) {
    mach_vm_address_t at =
        patcher.solveSymbol(index, t.functions[i].symbol, address, size);
    patcher.clearError();
    found[i] = reinterpret_cast<const uint8_t*>(at);
    if (at == 0) {
      if (i != 0) return {t.functions[i].symbol, "not found"};
      *stripped = true;
      search(t, textOf(image), found);
      break;
    }
  }
  return check(t, image, found);
}

}  // namespace codecheck
