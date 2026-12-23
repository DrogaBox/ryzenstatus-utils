// The tables of the kexts, for the programs that check them on the host.
#pragma once
#include "encode_code.hpp"
#include "jpeg_code.hpp"
#include "recover_code.hpp"

struct Checked {
  const char* kext;
  const char* bundle;
  const codecheck::Table* table;
};
constexpr Checked kChecked[]{
    {"VCNEncodeFloor", "com.apple.kext.AMDRadeonX6000HWLibs",
     &encodecode::kFloor6000},
    {"VCNEncodeFloor", "com.apple.kext.AMDRadeonX6800HWLibs",
     &encodecode::kFloor6800},
    // the part of VCNEncodeFloor that restarts a hung video engine: without it
    // the clock floor goes on
    {"engine recovery", "com.apple.kext.AMDRadeonX6000HWLibs",
     &recovercode::kVcn6000},
    {"engine recovery", "com.apple.kext.AMDRadeonX6800HWLibs",
     &recovercode::kVcn6800},
    {"engine recovery", "com.apple.kext.AMDRadeonX6000", &recovercode::kAccel},
    {"VCNJpeg", "com.apple.kext.AMDRadeonX6000HWLibs", &jpegcode::kHWLibs},
    {"VCNJpeg", "com.apple.kext.AMDRadeonX6000", &jpegcode::kX6000},
};
