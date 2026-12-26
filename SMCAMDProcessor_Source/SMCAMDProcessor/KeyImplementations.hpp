//
//  KeyImplementations.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 2/12/20.
//

#ifndef KeyImplementations_hpp
#define KeyImplementations_hpp


#include "SMCAMDProcessor.hpp"



class AMDRyzenCPUPowerManagement;


class AMDSupportVsmcValue : public VirtualSMCValue {
protected:
    AMDRyzenCPUPowerManagement *provider;
    size_t package;
    size_t core;
public:
    AMDSupportVsmcValue(AMDRyzenCPUPowerManagement *provider, size_t package, size_t core=0) : provider(provider), package(package), core(core) {}
};


class TempPackage : public AMDSupportVsmcValue { using AMDSupportVsmcValue::AMDSupportVsmcValue; protected: SMC_RESULT readAccess() override; };
class TempCore    : public AMDSupportVsmcValue { using AMDSupportVsmcValue::AMDSupportVsmcValue; protected: SMC_RESULT readAccess() override; };

class EnergyPackage: public AMDSupportVsmcValue
{ using AMDSupportVsmcValue::AMDSupportVsmcValue; protected: SMC_RESULT readAccess() override; };

// === Sensor values ===
// Every readAccess() returns the provider's cached sample (refreshed by its
// work loop every HF_TEMP_SAMPLE_PERIOD); none touches hardware on the SMC
// reader's thread.

// RGPUTempValue: GPU temperature; `package` is the GPU index.
class RGPUTempValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// RGPUPowerValue: GPU package power in watts; registered only for GPUs that
// report it (gpuSupportsPower).
class RGPUPowerValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// CoreVoltageValue: SVI2 core voltage in volts (flt), from the provider's
// cache; 0 while the plane reading is not trusted.
class CoreVoltageValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// SocVoltageValue: SVI2 SoC plane voltage in volts (flt), from cache.
class SocVoltageValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// BoardTempValue: Super I/O motherboard temperature (SP78) from cache.
// `package` is the temperature slot index (0=SYSTIN, 1=CPUTIN, 2=AUXTIN0).
class BoardTempValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// DIMMTempValue: JC42.4 DDR4 memory temperature (SP78) from lock-free cache.
class DIMMTempValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// CorePowerValue: summed per-core power in watts (sp96). A read stamps the
// provider's SMC demand so its sampler keeps running while an app shows it.
class CorePowerValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

// FanSpeedValue: Super I/O tachometer in RPM (fpe2); `package` is the fan
// header index. Served from the provider's cache (refreshFanTelemetryIfStale),
// an untrusted reading reports 0.
class FanSpeedValue : public AMDSupportVsmcValue {
    using AMDSupportVsmcValue::AMDSupportVsmcValue;
protected:
    SMC_RESULT readAccess() override;
};

#endif /* KeyImplementations_hpp */
