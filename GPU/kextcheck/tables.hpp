// The tables of the kexts, for the programs that check them on the host.
#pragma once
#include "encode_code.hpp"
#include "jpeg_code.hpp"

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
    {"VCNJpeg", "com.apple.kext.AMDRadeonX6000HWLibs", &jpegcode::kHWLibs},
    {"VCNJpeg", "com.apple.kext.AMDRadeonX6000", &jpegcode::kX6000},
};
