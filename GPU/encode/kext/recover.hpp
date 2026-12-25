//
//  recover.hpp - the recovery of a hung video engine inside VCNEncodeFloor:
//  recover.cpp hooks Apple's driver, recover_logic.hpp says what is done.
//
#pragma once
#include <Headers/kern_api.hpp>
#include <Headers/kern_patcher.hpp>

namespace recover {

// At the start of the plug-in. After -vcnrecoveroff nothing is hooked.
void start();

// A hardware library loaded: 0 for AMDRadeonX6000HWLibs, 1 for
// AMDRadeonX6800HWLibs.
constexpr size_t kLibraries = 2;
void library(size_t k, KernelPatcher& patcher, size_t index,
             mach_vm_address_t address, size_t size);

}  // namespace recover
