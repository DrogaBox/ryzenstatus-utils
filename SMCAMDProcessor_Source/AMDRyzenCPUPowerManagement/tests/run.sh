#!/bin/zsh
# User-space tests of the CPU kext: the GPU that feeds the fan curve and its
# temperature, the core a waking thread goes to, the core ranking out of ACPI
# CPPC, and the small decisions of the driver.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror gpu_fan_source_test.cpp -o "$OUT/gpu_fan_source_test"
"$OUT/gpu_fan_source_test"
xcrun clang -std=gnu11 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -fsanitize=address,undefined \
    -Istub wake_core_test.c -o "$OUT/wake_core_test"
"$OUT/wake_core_test"

# The rest lives in the driver's classes; the tests run those very lines. cut_out <file> <first line> <last line, left out> fails when the
# source no longer has them.
cut_out() {
    awk -v first="$2" -v last="$3" '
        index($0, first) == 1 { on = 1 }
        on && index($0, last) == 1 { done = 1; exit }
        on { print }
        END { exit !done }' "$1"
}
DRIVER=../AMDRyzenCPUPowerManagement
cut_out $DRIVER.hpp "    // ACPI CPPC (Linux amd-pstate" "    // CC6 idle (selector 61)" > "$OUT/cppc_declarations.inc"
{
    cut_out $DRIVER.cpp "void AMDRyzenCPUPowerManagement::cppcPerfRange(" "bool AMDRyzenCPUPowerManagement::"
    cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::pccCommand(" "void AMDRyzenCPUPowerManagement::setCPBState("
} > "$OUT/cppc_functions.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" cppc_ranking_test.cpp -o "$OUT/cppc_ranking_test"
"$OUT/cppc_ranking_test"

{
    cut_out ../AMDGPU.cpp "static constexpr UInt32 mmCG_MULT_THERMAL_STATUS_SI" "// SMU7 mailbox"
    cut_out ../AMDGPU.cpp "// MARK: - Temperature" "// MARK: - Power"
} > "$OUT/gpu_temperature.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" gpu_temperature_test.cpp -o "$OUT/gpu_temperature_test"
"$OUT/gpu_temperature_test"

{
    cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::getPCIService(" "#pragma mark - GPU Enumeration"
    cut_out $DRIVER.cpp "uint32_t AMDRyzenCPUPowerManagement::smnRead32(" "#pragma mark - SMU Command Sets"
} > "$OUT/root_complex.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" root_complex_test.cpp -o "$OUT/root_complex_test"
"$OUT/root_complex_test"

cut_out $DRIVER.hpp "    static constexpr bool countsInstructionsRight(" "    // IRPerfCount" > "$OUT/instruction_counter_check.inc"
cut_out $DRIVER.cpp "void AMDRyzenCPUPowerManagement::reapplyPerCoreConfig(" "// C0 share" > "$OUT/instruction_counter.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" instruction_counter_test.cpp -o "$OUT/instruction_counter_test"
"$OUT/instruction_counter_test"

cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::readFirmwareBoard(" "#pragma mark - Board Controller" > "$OUT/firmware_board.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" firmware_board_test.cpp -o "$OUT/firmware_board_test"
"$OUT/firmware_board_test"

cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::readResetStatus(" "// OpenCore with UpdateSMBIOSMode" > "$OUT/reset_status.inc"
cut_out ../AMDRyzenCPUPMUserClient.cpp "        case 109: {" "        // Get Curve Optimizer offsets" > "$OUT/reset_status_selector.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" reset_status_test.cpp -o "$OUT/reset_status_test"
"$OUT/reset_status_test"

cut_out $DRIVER.hpp "    // Sensors of the board's embedded controller" "    // Memory modules that have a temperature sensor" > "$OUT/board_ec_public.inc"
cut_out $DRIVER.hpp "    bool findBoardEC();" "    static bool anotherMemoryBusDriver();" > "$OUT/board_ec_private.inc"
cut_out $DRIVER.cpp "void AMDRyzenCPUPowerManagement::initBoardEC(" "#pragma mark - Memory Modules" > "$OUT/board_ec_functions.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" -I../SuperIO/tests/stub board_ec_worker_test.cpp -o "$OUT/board_ec_worker_test"
"$OUT/board_ec_worker_test"

cut_out $DRIVER.hpp "    // Memory modules that have a temperature sensor" "    // Fan telemetry (tachometers" > "$OUT/dimm_public.inc"
cut_out $DRIVER.hpp "    static bool anotherMemoryBusDriver();" "    bool serviceInitialized" > "$OUT/dimm_private.inc"
cut_out $DRIVER.cpp "#pragma mark - Memory Modules" "#pragma mark - MSR Access" > "$OUT/dimm_functions.inc"
cut_out ../AMDRyzenCPUPMUserClient.cpp "        case 116: {" "        default: {" > "$OUT/dimm_selector.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" -I../SuperIO/tests/stub dimm_worker_test.cpp -o "$OUT/dimm_worker_test"
"$OUT/dimm_worker_test"

cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::matchPropertyTable(" "#pragma mark - PCI & Board Info Helpers" > "$OUT/kext_pair.inc"
VERSION="$(sed -n 's/^MARKETING_VERSION = //p' ../../Config/Version.xcconfig)"
plist() { plutil -extract "$2" raw -o - "../../$1/Info.plist" | sed "s/\$(MARKETING_VERSION)/$VERSION/"; }
grep -q '<string>$(CURRENT_PROJECT_VERSION)</string>' ../../AMDRyzenCPUPowerManagement/Info.plist
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" kext_pair_test.cpp -o "$OUT/kext_pair_test"
"$OUT/kext_pair_test" "$(sed -n 's/^CURRENT_PROJECT_VERSION = //p' ../../Config/Version.xcconfig)" \
    "$(plist AMDRyzenCPUPowerManagement OSBundleCompatibleVersion)" \
    "$(plist SMCAMDProcessor CFBundleShortVersionString)" \
    "$(plist SMCAMDProcessor 'OSBundleLibraries.wtf\.spinach\.AMDRyzenCPUPowerManagement')" \
    "$(plist SMCAMDProcessor 'IOKitPersonalities.wtf\.spinach\.SMCAMDProcessor.AMDRyzenDriverVersion')" \
    "$(plist AMDRyzenCPUPowerManagement 'IOKitPersonalities.wtf\.spinach\.AMDRyzenCPUPowerManagement.AMDRyzenDriverVersion')"

{
    cut_out $DRIVER.cpp "void AMDRyzenCPUPowerManagement::stopWorkLoop(" "// The thread holds a reference"
    cut_out $DRIVER.cpp "IOReturn AMDRyzenCPUPowerManagement::setPowerState(" "// Why the chipset last reset"
} > "$OUT/sleep.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -fsanitize=address,undefined \
    -I"$OUT" sleep_test.cpp -o "$OUT/sleep_test"
"$OUT/sleep_test"

cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::applyEPPControl(" "#pragma mark - ACPI CPPC" > "$OUT/cppc_mode.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" cppc_mode_test.cpp -o "$OUT/cppc_mode_test"
"$OUT/cppc_mode_test"

cut_out $DRIVER.cpp "bool AMDRyzenCPUPowerManagement::pccCommand(" "void AMDRyzenCPUPowerManagement::setCPBState(" > "$OUT/cppc_acpi.inc"
cut_out $DRIVER.cpp "    // Firmware (boot) or S3 (wake) left CPPC_ENABLE" "    // -amdcppcactive engages CPPC" \
    > "$OUT/cppc_reset.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" cppc_late_test.cpp -o "$OUT/cppc_late_test"
"$OUT/cppc_late_test"

cut_out $DRIVER.cpp "static constexpr float    kOC_THERMAL_LIMIT_DEFAULT_C" "bool ADDPR(debugEnabled)" > "$OUT/oc_heat_constants.inc"
{
    cut_out $DRIVER.cpp "int AMDRyzenCPUPowerManagement::setOverclockFreqAllCores(" "// Program the cHTC thermal limit"
    cut_out $DRIVER.cpp "void AMDRyzenCPUPowerManagement::updatePackageTemp(" "#pragma mark - P-State & Debug"
} > "$OUT/oc_heat.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" oc_heat_test.cpp -o "$OUT/oc_heat_test"
"$OUT/oc_heat_test"

cut_out $DRIVER.hpp "#define MAX_FAN_CURVES" "static IOPMPowerState powerStates" > "$OUT/fan_curve_constants.inc"
cut_out $DRIVER.hpp "    // GPU temperature of the fan curves" "    // The client that last set gpuTempC" > "$OUT/fan_curve_gpu.inc"
cut_out $DRIVER.cpp "void AMDRyzenCPUPowerManagement::evaluateFanCurves(" "#pragma mark - GPU Public Accessors" > "$OUT/fan_curve.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" fan_curve_test.cpp -o "$OUT/fan_curve_test"
"$OUT/fan_curve_test"

cut_out ../AMDRyzenCPUPMUserClient.cpp "        case 102: {" "        // Set GPU temperature (used by the app" > "$OUT/fan_mapping_selector.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" fan_mapping_test.cpp -o "$OUT/fan_mapping_test"
"$OUT/fan_mapping_test"

cut_out ../AMDRyzenCPUPMUserClient.cpp "        case 95: {" "        // Read raw SuperIO register" > "$OUT/fan_owner_selectors.inc"
cut_out ../AMDRyzenCPUPMUserClient.cpp "        case 101: {" "        // Set GPU temperature (used by the app" >> "$OUT/fan_owner_selectors.inc"
cut_out ../AMDRyzenCPUPMUserClient.cpp "void AMDRyzenCPUPMUserClient::releaseOwnedState(" "IOReturn AMDRyzenCPUPMUserClient::clientClose(" > "$OUT/fan_owner_release.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" fan_owner_test.cpp -o "$OUT/fan_owner_test"
"$OUT/fan_owner_test"

cut_out ../AMDRyzenCPUPMUserClient.cpp "        case 98: {" "        // Map physical fan to curve" > "$OUT/selector_range.inc"
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$OUT" selector_range_test.cpp -o "$OUT/selector_range_test"
"$OUT/selector_range_test"

# IOLog has no floating point: a "%.1f" loses its number.
if grep -rnE '"[^"]*%[-+ #0-9.]*l?[aefgAEFG]' ../.. --include='*.cpp' --include='*.hpp' --include='*.c' \
    --exclude-dir=tests --exclude-dir=Tools; then
    echo "FAIL floating point in a kernel log line"
    exit 1
fi
echo "log lines: no floating point"
