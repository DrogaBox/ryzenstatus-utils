//
//  AMDRyzenCPUPowerManagementUserClient.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 2/4/20.
//

#include "AMDRyzenCPUPMUserClient.hpp"

OSDefineMetaClassAndStructors(AMDRyzenCPUPMUserClient, IOUserClient);


bool AMDRyzenCPUPMUserClient::initWithTask(task_t owningTask,
                                             void *securityToken,
                                             UInt32 type,
                                             OSDictionary *properties){

    if(!IOUserClient::initWithTask(owningTask, securityToken, type, properties)){
        return false;
    }

    token = securityToken;
    // Retain our own reference to the owning task. The task_t
    // handed to initWithTask is NOT retained for us; hasPrivilege() dereferences
    // fOwningTask on every privileged call, which can race with client death
    // (use-after-free window). We balance this retain in free().
    fOwningTask = owningTask;
    task_reference(owningTask);

    proc_t proc = (proc_t)get_bsdtask_info(owningTask);
    if (!proc) return false;

    // Capture binary name for audit logging only — never use it for authorization.
    proc_name(proc_pid(proc), taskProcessBinaryName, sizeof(taskProcessBinaryName));
    taskProcessBinaryName[sizeof(taskProcessBinaryName) - 1] = '\0';

    // Authorization model (v3.16.1):
    // - Always allow the UserClient connection so monitoring apps (menu bar) can
    //   open the service as a normal user and read telemetry.
    // - Privilege for WRITE selectors (MSR/SMU/fan/Curve Optimizer) is enforced
    //   per-call via hasPrivilege() — root or boot-arg -amdpnopchk only.
    // - Do NOT return false for non-root here: that makes IOServiceOpen fail and
    //   the GUI shows a false "kext not found" error.
    // kauth_cred_proc_ref() increments the refcount; we must balance it with
    // kauth_cred_unref() after reading the UID to avoid a kernel memory leak.
    kauth_cred_t cred = kauth_cred_proc_ref(proc);
    bool isRoot = (proc_suser(proc) == 0 || kauth_cred_getuid(cred) == 0);
    kauth_cred_unref(&cred);
    bool isDebugBypass = checkKernelArgument("-amdpnopchk");

    if (isDebugBypass) {
        IOLog("⚠️ WARNING: -amdpnopchk boot-arg is active. Privilege checks are DISABLED.\n");
        IOLog("⚠️ WARNING: This boot-arg is FOR DEVELOPMENT ONLY. DO NOT USE IN PRODUCTION.\n");
    }

    if (isRoot || isDebugBypass) {
        IOLog("AMDRyzenCPUPMUserClient: ACCEPTED privileged pid=%d binary='%s' (root=%d debug=%d)\n",
              proc_pid(proc), taskProcessBinaryName, isRoot, isDebugBypass);
    } else {
        IOLog("AMDRyzenCPUPMUserClient: ACCEPTED read-only pid=%d binary='%s' (writes require root or -amdpnopchk)\n",
              proc_pid(proc), taskProcessBinaryName);
    }

    return true;
}

bool AMDRyzenCPUPMUserClient::start(IOService *provider){
    IOLog("AMDRyzenCPUPMUserClient::start\n");
    bool success = IOService::start(provider);
    if(success){
        fProvider = OSDynamicCast(AMDRyzenCPUPowerManagement, provider);
    }
    return success;
}

void AMDRyzenCPUPMUserClient::stop(IOService *provider){
    IOLog("AMDRyzenCPUPMUserClient::stop\n");
    // stop() can run without clientClose(). Release the client's state while
    // the provider and its locks are still valid; free() repeats this only
    // when stop() did not run first, and the owner tokens make it idempotent.
    releaseOwnedState();
    fProvider = nullptr;
    IOService::stop(provider);
}

// Give back everything this client still owns. The owner tokens make it safe
// to call from clientClose(), stop() and free() in any order: only the first
// call releases a fan or clears the GPU temperature.
void AMDRyzenCPUPMUserClient::releaseOwnedState() {
    AMDRyzenCPUPowerManagement *provider = fProvider;
    if (!provider) return;
    if (provider->superIOLock) {
        IOLockLock(provider->superIOLock);
        // A curve can be mapped before a chip is found (selector 90 probes
        // again), so its owner goes without one too: a fan left to a program
        // that is gone would be nobody's to give back.
        const int fanCount = provider->superIO ? provider->superIO->getNumberOfFans() : 0;
        int released = 0;
        for (int i = 0; i < AMDRyzenCPUPowerManagement::kMAX_FANS; i++) {
            if (provider->fanOwner[i] != (const void *)this) continue;
            provider->fanOwner[i] = nullptr;
            provider->fanToCurveMap[i] = -1;
            provider->fanHandover.forget(i);
            if (i < fanCount) {
                provider->superIO->setDefaultFanControl(i);
                released++;
            }
            provider->lastAppliedPWM[i] = 0;
            provider->lastPWMAssertMs[i] = 0;
        }
        if (released) {
            IOLog("AMDRyzenCPUPMUserClient: released %d fan(s) to BIOS control\n", released);
        }
        IOLockUnlock(provider->superIOLock);
    }

    if (provider->controlLock) {
        IOLockLock(provider->controlLock);
        if (provider->cppcLimitsOwner == (const void *)this) {
            provider->cppcLimitsOwner = nullptr;
            if (provider->cppcMinPerfLimit != 0 || provider->cppcMaxPerfLimit != 0) {
                const bool lifted = provider->setCppcPerfLimits(0, 0);
                IOLog("AMDRyzenCPUPMUserClient: released the CPPC perf limits (%s)\n",
                      lifted ? "full range" : "apply failed");
            }
        }
        if (provider->gpuTempOwner == (const void *)this) {
            provider->gpuTempOwner = nullptr;
            provider->gpuTempC = 0.0f;
            IOLog("AMDRyzenCPUPMUserClient: cleared the GPU temperature\n");
        }
        IOLockUnlock(provider->controlLock);
    }
}

IOReturn AMDRyzenCPUPMUserClient::clientClose() {
    //
    // Dead-man switch.
    //
    // clientClose() is the ONLY kernel callback guaranteed to run when the
    // userspace client goes away — including SIGKILL, a crash or a force quit,
    // none of which reach AppDelegate.applicationWillTerminate and its
    // resetFansToAutoSync().
    //
    // Why this matters: a fan in manual mode has fanToCurveMap[fan] == -1, so
    // evaluateFanCurves() skips it entirely. Nothing in the kernel ever writes
    // it again, and the manual-mode thermal guard lives in the app's 1.5 s
    // timer. A crash while a fan sat at PWM 3 (~1 % duty) left that fan latched
    // at 1 % indefinitely, with no guard and no airflow.
    //
    // Handing every fan back to BIOS/SmartFan is the correct failure mode: the
    // firmware controller is always safe, never stalls and needs no client.
    // Curve-mode fans are released too — they are re-uploaded and re-mapped on
    // the next client connection (selectors 101/102).
    //
    // Only reset the fans this client still owns (cases 95, 96, 97, 101,
    // 102). A transient read-only client (such as --selftest or --sensors)
    // owns none, and another client's fans are left alone.
    // The same release covers the CPPC limits (selector 69) and the GPU
    // temperature (selector 103); see releaseOwnedState().
    releaseOwnedState();

    terminate();
    return kIOReturnSuccess;
}

// Balance the task_reference() taken in initWithTask(). free()
// is the final teardown point for every IOService exit path, so releasing the
// extra task reference here closes the use-after-free window in hasPrivilege().
void AMDRyzenCPUPMUserClient::free() {
    // A client can be freed without clientClose() or stop() running first.
    // Release its fans, CPU limits and GPU temperature while the provider and
    // its locks are still valid; the owner tokens make a second release a no-op.
    releaseOwnedState();
    if (fOwningTask) {
        task_deallocate(fOwningTask);
        fOwningTask = nullptr;
    }
    IOUserClient::free();
}

bool AMDRyzenCPUPMUserClient::hasPrivilege(uint32_t selector, bool quiet){
    // Boot-arg bypass: allow writes without root when -amdpnopchk is present
    if (fProvider && fProvider->disablePrivilegeCheck) return true;

    // Re-validate root privilege on every call. This adds a small
    // per-call overhead but is negligible for write selectors that are invoked
    // infrequently (user-initiated control changes). It prevents a scenario
    // where a process opens a UserClient connection as root, then drops
    // privileges — the cached flag would incorrectly remain true.
    proc_t proc = (proc_t)get_bsdtask_info(fOwningTask);
    if (proc) {
        // Take a credential reference for the read, as initWithTask does.
        kauth_cred_t cred = kauth_cred_proc_ref(proc);
        bool privileged = (proc_suser(proc) == 0 || kauth_cred_getuid(cred) == 0);
        kauth_cred_unref(&cred);
        if (privileged)
            return true;
    }

    if (!quiet) {
        IOLog("AMDRyzenCPUPMUserClient: DENIED select %u pid=%d binary='%s' (need root or -amdpnopchk)\n",
              selector, proc_selfpid(), taskProcessBinaryName);
    }
    return false;
}

IOReturn AMDRyzenCPUPMUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *arguments,
                                                 IOExternalMethodDispatch *dispatch,
                                                   OSObject *target, void *reference){
    AMDRyzenCPUPowerManagement *provider = fProvider;
    if (!provider) return kIOReturnNotReady;

    // Surface kext-load alerts at most once across concurrent UserClient
    // connections, without blocking this call on the dialog.
    if (provider->kextloadAlerts && provider->kunc_alert) {
        provider->showLoadAlertAsync();
    }

    provider->registerRequest();

    //
    // Centralized pre-switch validation gate.
    //
    // This driver overrides externalMethod() directly and ignores the `dispatch`
    // argument, so IOUserClient's own checkScalarInputCount /
    // checkStructureInputSize / checkScalarOutputCount /
    // checkStructureOutputSize are never applied. All ~70 cases below validate
    // by hand and are currently correct — but there is no single place a
    // reviewer can check, and each new selector re-litigates the question.
    //
    // This gate enforces the invariants that hold for EVERY selector, so an
    // omission in a future case cannot reach a memcpy.
    //
    // Output buffers: a selector that fills a fixed-size structure rejects an
    // undersized buffer up front (nothing partial, nothing uninitialized can
    // reach user space) and then reports exactly the size it wrote. IOKit
    // forbids reporting more than the caller supplied.
    //
    if (arguments->structureInputSize > 0 && !arguments->structureInput) {
        IOLog("AMDRyzenCPUPMUserClient: selector %u declared %u input bytes with a null pointer\n",
              selector, (unsigned)arguments->structureInputSize);
        return kIOReturnBadArgument;
    }
    if (arguments->structureOutputSize > 0 && !arguments->structureOutput) {
        IOLog("AMDRyzenCPUPMUserClient: selector %u declared %u output bytes with a null pointer\n",
              selector, (unsigned)arguments->structureOutputSize);
        return kIOReturnBadArgument;
    }
    if (arguments->scalarInputCount > 16 || arguments->scalarOutputCount > 16) {
        // Defensive: IOKit caps these at 16, but the switch below indexes
        // scalarInput[0..1] after only checking the count for equality.
        return kIOReturnBadArgument;
    }
    // Selectors that leave the caller's count untouched would otherwise hand
    // back whatever the reply buffer held.
    if (arguments->scalarOutput && arguments->scalarOutputCount > 0) {
        bzero(arguments->scalarOutput, arguments->scalarOutputCount * sizeof(uint64_t));
    }

    switch (selector) {

        //Get PStateDef raw values for core 0
        case 0: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = (provider->kMSR_PSTATE_LEN) * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(uint64_t) < provider->kMSR_PSTATE_LEN) ? (maxLen / sizeof(uint64_t)) : provider->kMSR_PSTATE_LEN;

            for(uint32_t i = 0; i < copyCount; i++){
                dataOut[i] = provider->PStateDef_perCore[i];
            }

            break;
        }


        //Get PStateDef floating point clock values for core 0
        case 1: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = (provider->kMSR_PSTATE_LEN) * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            float *dataOut = (float*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(float) < provider->kMSR_PSTATE_LEN) ? (maxLen / sizeof(float)) : provider->kMSR_PSTATE_LEN;

            for(uint32_t i = 0; i < copyCount; i++){
                dataOut[i] = provider->PStateDefClock_perCore[i];
            }

            break;
        }

        case 2: {
            // Clamp to MaxCpus to prevent OOB read from effFreq_perCore[64] on >64-core machines
            uint32_t numPhyCores = provider->totalNumberOfPhysicalCores;
            if (numPhyCores > CPUInfo::MaxCpus) numPhyCores = CPUInfo::MaxCpus;

            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = numPhyCores;

            uint32_t requiredSize = numPhyCores * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            float *dataOut = (float*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(float) < numPhyCores) ? (maxLen / sizeof(float)) : numPhyCores;

            for(uint32_t i = 0; i < copyCount; i++){
                dataOut[i] = provider->effFreq_perCore[i];
            }

            break;
        }

        case 3: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 1 * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            float *dataOut = (float*) arguments->structureOutput;
            if (maxLen >= sizeof(float)) {
                dataOut[0] = provider->PACKAGE_TEMPERATURE_perPackage[0];
            }
            break;
        }

        // Packed float array: [package power W, package temp °C, P-state
        // control, clock of core 0, core 1, ...]. Layout is ABI with the app.
        case 4: {
            uint32_t numPhyCores = provider->totalNumberOfPhysicalCores;
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = numPhyCores;   // keep the REAL count for the app

            // Cap at CPUInfo::MaxCpus — effFreq_perCore is sized [MaxCpus];
            // the un-capped loop read past the array on >64-physical-core machines (OOB
            // read / infoleak) and inflated requiredSize past every userspace buffer.
            uint32_t effectiveCores = (numPhyCores < CPUInfo::MaxCpus) ? numPhyCores : CPUInfo::MaxCpus;
            uint32_t requiredSize = (effectiveCores + 3) * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint32_t copyLen = (maxLen < requiredSize) ? maxLen : requiredSize;
            float *dataOut = (float*) arguments->structureOutput;

            if (copyLen >= 1 * sizeof(float)) dataOut[0] = (float)provider->uniPackagePowerW;
            if (copyLen >= 2 * sizeof(float)) dataOut[1] = provider->PACKAGE_TEMPERATURE_perPackage[0];
            if (copyLen >= 3 * sizeof(float)) dataOut[2] = (float)provider->PStateCtl;

            uint32_t copyCount = (copyLen > 3 * sizeof(float)) ? (copyLen - 3 * sizeof(float)) / sizeof(float) : 0;
            for(uint32_t i = 0; i < copyCount; i++){
                dataOut[i + 3] = provider->effFreq_perCore[i];
            }

            break;
        }

        //Get per core raw load index
        case 5: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 1 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = 0;
                uint32_t numLogCores = provider->totalNumberOfLogicalCores;
                if (numLogCores > CPUInfo::MaxCpus) {
                    numLogCores = CPUInfo::MaxCpus;
                }
                for(uint32_t i = 0; i < numLogCores; i++){
                    dataOut[0] += provider->instructionDelta_perCore[i];
                }
            }

            break;
        }

        //Get per core load index
        case 6: {
            arguments->scalarOutputCount = 0;

            // Capped at MaxCpus like cases 2 and 4.
            uint32_t numPhyCores = provider->totalNumberOfPhysicalCores;
            if (numPhyCores > CPUInfo::MaxCpus) numPhyCores = CPUInfo::MaxCpus;
            uint32_t requiredSize = numPhyCores * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            float *dataOut = (float*) arguments->structureOutput;

            uint32_t lcpu_percore = 1;
            if (provider->totalNumberOfPhysicalCores > 0) {
                lcpu_percore = provider->totalNumberOfLogicalCores / provider->totalNumberOfPhysicalCores;
            }
            if (lcpu_percore == 0) {
                lcpu_percore = 1;
            }

            uint32_t copyCount = (maxLen / sizeof(float) < numPhyCores) ? (maxLen / sizeof(float)) : numPhyCores;

            for(uint32_t i = 0; i < copyCount; i++){
                float l = pmRyzen_avgload_pcpu(i * lcpu_percore);
                dataOut[i] = l;
            }

            break;
        }

        //Get basic CPUID
        //[Family, Model, Physical, Logical, L1_perCore, L2_perCore, L3]
        case 7: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = (8) * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(uint64_t) < 8) ? (maxLen / sizeof(uint64_t)) : 8;

            if (copyCount > 0) dataOut[0] = (uint64_t)provider->cpuFamily;
            if (copyCount > 1) dataOut[1] = (uint64_t)provider->cpuModel;
            if (copyCount > 2) dataOut[2] = (uint64_t)provider->totalNumberOfPhysicalCores;
            if (copyCount > 3) dataOut[3] = (uint64_t)provider->totalNumberOfLogicalCores;
            if (copyCount > 4) dataOut[4] = (uint64_t)provider->cpuCacheL1_perCore;
            if (copyCount > 5) dataOut[5] = (uint64_t)provider->cpuCacheL2_perCore;
            if (copyCount > 6) dataOut[6] = (uint64_t)provider->cpuCacheL3;
            if (copyCount > 7) dataOut[7] = (uint64_t)provider->cpuSupportedByCurrentVersion;

            break;
        }

        //Get AMDRyzenCPUPowerManagement Version String
        case 8: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = sizeof(xStringify(MODULE_VERSION));
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            char *dataOut = (char*) arguments->structureOutput;
            uint32_t copyLen = (maxLen < requiredSize) ? maxLen : requiredSize;
            for (uint32_t i = 0; i < copyLen; i++) {
                dataOut[i] = xStringify(MODULE_VERSION)[i];
            }

            break;
        }

        //Get PState
        case 9: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 1 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = provider->PStateCtl;
            }

            break;
        }

        //Set PState
        case 10: {
            if(!hasPrivilege(10)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            // controlLock protects PStateCtl + applyPowerControl as an atomic
            // Critical section against concurrent UserClient calls.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            provider->PStateCtl = (uint8_t)arguments->scalarInput[0];
            provider->applyPowerControl();
            if (provider->controlLock) IOLockUnlock(provider->controlLock);
            break;
        }

        // CPUSensorPacket: one-call telemetry snapshot (layout is ABI with CPUSensorPacket.swift)
        case 100: {
            arguments->scalarOutputCount = 0;
            uint32_t requiredSize = sizeof(AMDRyzenCPUPowerManagement::CPUSensorPacket);
            uint32_t maxLen = arguments->structureOutputSize;
            // Never report more than the caller's buffer holds (see "Output buffers").
            arguments->structureOutputSize = (maxLen < requiredSize) ? maxLen : requiredSize;

            if (!arguments->structureOutput || maxLen < requiredSize) {
                return kIOReturnBadArgument;
            }

            AMDRyzenCPUPowerManagement::CPUSensorPacket *packet = (AMDRyzenCPUPowerManagement::CPUSensorPacket*) arguments->structureOutput;
            // Zero the packet first. The trap copies out the whole
            // struct, and with fewer than 64 logical cores the tail of
            // coreFrequenciesMHz[] (plus any padding) stayed uninitialized —
            // an unprivileged kernel-heap infoleak of ~128 bytes per call.
            memset(packet, 0, sizeof(*packet));
            packet->packagePowerW = (float)provider->uniPackagePowerW;
            packet->packageTempC = provider->PACKAGE_TEMPERATURE_perPackage[0];
            packet->numLogicalCores = provider->totalNumberOfLogicalCores;
            packet->ccdCount = provider->ccdCount;
            for (uint32_t i = 0; i < 8; i++) {
                packet->ccdTemperatures[i] = (i < provider->ccdCount) ? provider->ccdTemperatures[i] : 0.0f;
            }
            // Deliberately i % physical, not the thread-adjacent i / lcpu_percore:
            // entries [0, physical) are then physical cores 0..N-1 in order, which
            // `RyzenStatus --selftest` prints as "coreN"; the SMT tail repeats them.
            // The app's min/avg/max readout sees the same values either way.
            for (uint32_t i = 0; i < 64 && i < provider->totalNumberOfLogicalCores; i++) {
                uint32_t phys = (provider->totalNumberOfPhysicalCores > 0)
                    ? (i % provider->totalNumberOfPhysicalCores) : i;
                packet->coreFrequenciesMHz[i] = provider->effFreq_perCore[phys];
            }
            break;
        }

        //Get CPB
        case 11: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 2 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = (uint64_t)provider->cpbSupported;
            }
            if (maxLen >= 2 * sizeof(uint64_t)) {
                dataOut[1] = (uint64_t)provider->getCPBState();
            }
            break;
        }

        //Set CPB
        case 12: {
            if(!hasPrivilege(12)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            if(!provider->cpbSupported)
                return kIOReturnNoDevice;

            provider->setCPBState(arguments->scalarInput[0]==1?true:false);

            break;
        }

        //Get PPM
        case 13: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 1 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = (uint64_t)(provider->getPMPStateLimit() == 0 ? 0 : 1);
            }
            break;
        }

        //Set PPM
        case 14: {
            if(!hasPrivilege(14)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            boolean_t enabled = arguments->scalarInput[0]==1?true:false;

            provider->setPMPStateLimit(enabled ? 1 : 0);

            break;
        }

        //Set PStateDef
        case 15: {
            if(!hasPrivilege(15))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 8)
                return kIOReturnBadArgument;


            provider->writePstate(arguments->scalarInput);

            break;
        }

        //get board info
        case 16: {
            //Let's give that one more try :)
            if(!provider->boardInfoValid)
                provider->fetchOEMBaseBoardInfo();

            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->boardInfoValid ? 1 : 0;

            uint32_t requiredSize = 128;
            uint32_t maxLen = arguments->structureOutputSize;
            uint32_t copyLen = maxLen < requiredSize ? maxLen : requiredSize;
            arguments->structureOutputSize = copyLen;

            if (!arguments->structureOutput || maxLen == 0) {
                return kIOReturnBadArgument;
            }

            char *dataOut = (char*) arguments->structureOutput;
            memset(dataOut, 0, copyLen);

            if (copyLen > 0) {
                size_t vendorCopy = copyLen < 64 ? copyLen : 64;
                strlcpy(dataOut, provider->boardVendor, vendorCopy);
            }
            if (copyLen > 64) {
                size_t nameCopy = (copyLen - 64) < 64 ? (copyLen - 64) : 64;
                strlcpy(dataOut + 64, provider->boardName, nameCopy);
            }

            break;
        }

        case 17: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 1 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = (uint64_t)(provider->getHPcpus());
            }
            break;
        }

        //Get LPM
        case 18: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = 1 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = (uint64_t)(provider->getPMPStateLimit() == 2 ? 1 : 0);
            }
            break;
        }

        //Set LPM
        case 19: {
            if(!hasPrivilege(19)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            boolean_t enabled = arguments->scalarInput[0]==1?true:false;

            provider->setPMPStateLimit(enabled ? 2 : 1);

            break;
        }

        //Get CCD temperatures
        case 20: {
            uint32_t ccdCount = provider->ccdCount;
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = ccdCount;

            uint32_t requiredSize = ccdCount * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            float *dataOut = (float*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(float) < ccdCount) ? (maxLen / sizeof(float)) : ccdCount;

            // Telemetry read: individual float reads are naturally aligned and atomic on x86_64
            for(uint32_t i = 0; i < copyCount; i++){
                dataOut[i] = provider->ccdTemperatures[i];
            }

            break;
        }

        // Get CPPC Highest Performance values per logical core
        // (the preferred-core ranking). From the CPPC MSRs or, since 3.47.0,
        // from ACPI CPPC; 0 for a CPU whose value is not known.
        case 21: {
            // Clamp to MaxCpus to prevent OOB read from cppcHighestPerf_perCore[64] on >64-thread machines
            uint32_t numLogicalCores = provider->totalNumberOfLogicalCores;
            if (numLogicalCores > CPUInfo::MaxCpus) numLogicalCores = CPUInfo::MaxCpus;

            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->cppcSupported ? 1 : 0;

            uint32_t requiredSize = numLogicalCores * sizeof(uint8_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint8_t *dataOut = (uint8_t*) arguments->structureOutput;
            uint32_t copyLen = (maxLen < requiredSize) ? maxLen : requiredSize;

            for(uint32_t i = 0; i < copyLen; i++) {
                dataOut[i] = provider->cppcHighestPerf_perCore[i];
            }
            break;
        }

        // Get C-State address configuration
        case 22: {
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->cstateAddrConfig;

            break;
        }

        // Deep C-state policy (read-only, no privilege).
        // Scalar output: [0] = 1 while idle cores stay out of CC6,
        //                [1] = raw CSTATE_ADDR (MSR C001_0073),
        //                [2] = CC6 idle on (selector 61),
        //                [3] = firmware C-state IO base (0 = none usable),
        //                [4] = CC6 idle can be switched on,
        //                [5] = CC6 forbidden by amdcstate=1.
        // Kexts before 3.40.0 report only [0] and [1]; a caller asking for
        // fewer outputs gets the first ones.
        case 34: {
            const uint64_t policy[] = {
                provider->c6IdleActive ? 0ULL : 1ULL,
                provider->cstateAddrConfig,
                provider->c6IdleActive ? 1ULL : 0ULL,
                provider->cstateIoBase,
                provider->c6IdleSupported() ? 1ULL : 0ULL,
                provider->c6Forbidden ? 1ULL : 0ULL,
            };
            const uint32_t count = (uint32_t)(sizeof(policy) / sizeof(policy[0]));
            if (arguments->scalarOutputCount > count) arguments->scalarOutputCount = count;
            for (uint32_t i = 0; i < arguments->scalarOutputCount; i++) {
                arguments->scalarOutput[i] = policy[i];
            }
            break;
        }

        // CC6 idle on/off (privileged, kext 3.40.0+). scalarInput[0] = 1/0.
        // Takes effect on the next idle entry of every core, no reboot.
        case 61: {
            if (!hasPrivilege(61)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;
            if (arguments->scalarInputCount != 1 || arguments->scalarInput[0] > 1)
                return kIOReturnBadArgument;
            if (!provider->c6IdleSupported()) return kIOReturnUnsupported;

            if (provider->controlLock) IOLockLock(provider->controlLock);
            bool ok = provider->setC6Idle(arguments->scalarInput[0] == 1);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);
            if (!ok) return kIOReturnError;
            break;
        }

        // Power-control capabilities (read-only, no privilege, kext 3.40.0+),
        // the one place the app learns what this CPU accepts.
        // [0] bitmask: 0 PPT/TDC/EDC, 1 APU power limit (PPT as STAPM/fast/
        //     slow), 2 cHTC limit, 3 PBO scalar, 4 OC mode + all-core
        //     frequency, 5 per-CCD frequency, 6 OC VID, 7 per-core Curve
        //     Optimizer, 8 all-core Curve Optimizer, 9 boost ceiling,
        //     10 PM table, 11 CC6 idle, 12 EPP writes reach the CPU.
        // [1] last OC VID written (0 = none), [2] all-core CO written
        //     (two's complement byte, valid when [3] = 1), [4] boost ceiling
        //     written in MHz (0 = none).
        case 62: {
            uint64_t caps = 0;
            if (provider->smuPptLimitsSupported())  caps |= 1ULL << 0;
            if (provider->smuApuLimitsSupported())  caps |= 1ULL << 1;
            if (provider->smuTctlSupported())       caps |= 1ULL << 2;
            if (provider->smuScalarSupported())     caps |= 1ULL << 3;
            if (provider->smuOcSupported())         caps |= 1ULL << 4;
            if (provider->smuOcPerCcdSupported())   caps |= 1ULL << 5;
            if (provider->smuOcVidSupported())      caps |= 1ULL << 6;
            if (provider->smuCoPerCoreSupported())  caps |= 1ULL << 7;
            if (provider->smuCoAllSupported())      caps |= 1ULL << 8;
            if (provider->smuBoostLimitSupported()) caps |= 1ULL << 9;
            if (provider->smuPmTableSupported())    caps |= 1ULL << 10;
            if (provider->c6IdleSupported())        caps |= 1ULL << 11;
            if (provider->cppcEppSupported())       caps |= 1ULL << 12;
            // Selectors 68/69: CPPC perf range (kext 3.41.0+).
            if (provider->cppcEppSupported())       caps |= 1ULL << 13;
            const uint64_t report[] = {
                caps,
                provider->ocVidCache,
                (uint64_t)(uint8_t)provider->curveOptimizerAllCache,
                provider->curveOptimizerAllSet ? 1ULL : 0ULL,
                provider->boostLimitMHzCache,
            };
            const uint32_t count = (uint32_t)(sizeof(report) / sizeof(report[0]));
            if (arguments->scalarOutputCount > count) arguments->scalarOutputCount = count;
            for (uint32_t i = 0; i < arguments->scalarOutputCount; i++) {
                arguments->scalarOutput[i] = report[i];
            }
            break;
        }

        // ACPI CPPC discovery report (read-only, no privilege, kext 3.40.0+).
        // Structure output, little-endian uint32 words:
        //   [0] supported, [1] error (AcpiCppcError), [2] CPUs with _CPC,
        //   [3] _CPC revision, [4] last PCC result, [5] last channel status,
        //   [6] MSR CPPC present;
        //   then for the first CPU with a _CPC, per used entry (highest,
        //   nominal, lowest non-linear, lowest, desired, min, max, enable,
        //   autonomous selection, EPP): isRegister, space, bitWidth|bitOffset<<8,
        //   subspace, offset (low 32 bits), integer value (low 32 bits);
        //   then per subspace 0..7: present, type, base low, base high,
        //   length, doorbell space, doorbell address low, latency us.
        case 63: {
            arguments->scalarOutputCount = 0;
            const auto &a = provider->acpiCppc;
            const uint32_t words = 7 + provider->kCpcUsedCount * 6 + provider->kPccMaxSubspaces * 8;
            const uint32_t required = words * (uint32_t)sizeof(uint32_t);
            if (arguments->structureOutputSize < required || !arguments->structureOutput)
                return kIOReturnBadArgument;
            arguments->structureOutputSize = required;
            uint32_t *out = (uint32_t *)arguments->structureOutput;
            uint32_t w = 0;
            out[w++] = a.supported ? 1 : 0;
            out[w++] = a.error;
            out[w++] = a.cpuCount;
            out[w++] = a.cpcRevision;
            out[w++] = (uint32_t)a.lastResult;
            out[w++] = a.lastStatus;
            out[w++] = provider->cppcMsrSupported ? 1 : 0;
            uint32_t first = 0;
            while (first < CPUInfo::MaxCpus && !a.cpc[first][provider->kSlotEpp].isRegister) first++;
            for (uint32_t i = 0; i < provider->kCpcUsedCount; i++) {
                const auto *v = first < CPUInfo::MaxCpus ? &a.cpc[first][i] : nullptr;
                out[w++] = (v && v->isRegister) ? 1 : 0;
                out[w++] = v ? v->reg.space : 0;
                out[w++] = v ? (uint32_t)v->reg.bitWidth | ((uint32_t)v->reg.bitOffset << 8) : 0;
                out[w++] = v ? v->reg.accessSize : 0;
                out[w++] = v ? (uint32_t)v->reg.address : 0;
                out[w++] = v ? (uint32_t)v->integer : 0;
            }
            for (uint32_t id = 0; id < provider->kPccMaxSubspaces; id++) {
                const auto &p = a.pcc[id];
                out[w++] = p.present ? 1 : 0;
                out[w++] = p.type;
                out[w++] = (uint32_t)p.base;
                out[w++] = (uint32_t)(p.base >> 32);
                out[w++] = (uint32_t)p.length;
                out[w++] = p.doorbell.space;
                out[w++] = (uint32_t)p.doorbell.address;
                out[w++] = p.latencyUs;
            }
            break;
        }

        // ACPI CPPC capability read (privileged: it rings the PCC doorbell,
        // kext 3.40.0+). Sends one PCC READ on every used subspace and
        // returns, for the first CPU with a _CPC: [0] highest, [1] nominal,
        // [2] lowest non-linear, [3] lowest, [4] EPP register value,
        // [5] channel status. Changes no setting.
        case 64: {
            if (!hasPrivilege(64)) return kIOReturnNotPrivileged;
            if (!provider->acpiCppc.supported) return kIOReturnUnsupported;
            auto &a = provider->acpiCppc;
            uint32_t first = 0;
            while (first < CPUInfo::MaxCpus && !a.cpc[first][provider->kSlotEpp].isRegister) first++;
            if (first >= CPUInfo::MaxCpus) return kIOReturnUnsupported;

            if (provider->controlLock) IOLockLock(provider->controlLock);
            // The PCC channel is serialised by rendezvousLock, which the
            // thermal path through applyEPPControl() holds without controlLock.
            if (provider->rendezvousLock) IOLockLock(provider->rendezvousLock);
            bool ok = true;
            for (uint32_t id = 0; id < provider->kPccMaxSubspaces && ok; id++) {
                if (a.pcc[id].present) ok = provider->pccCommand(a.pcc[id], 0x00);
            }
            uint64_t values[5] = {};
            const uint8_t slots[5] = { provider->kSlotHighest, provider->kSlotNominal,
                                       provider->kSlotLowestNonlinear, provider->kSlotLowest,
                                       provider->kSlotEpp };
            for (uint32_t i = 0; i < 5 && ok; i++) ok = provider->cpcRead(a.cpc[first][slots[i]], values[i]);
            if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);
            if (!ok) return kIOReturnTimeout;

            const uint64_t report[] = { values[0], values[1], values[2], values[3], values[4], a.lastStatus };
            const uint32_t count = (uint32_t)(sizeof(report) / sizeof(report[0]));
            if (arguments->scalarOutputCount > count) arguments->scalarOutputCount = count;
            for (uint32_t i = 0; i < arguments->scalarOutputCount; i++) arguments->scalarOutput[i] = report[i];
            break;
        }

        // OC VID (privileged, kext 3.40.0+): scalarInput[0] = SVI2 VID
        // 16..120 (1.45..0.80 V). Needs OC mode enabled by this driver.
        // All-core Curve Optimizer (66): scalarInput[0] = margin -30..+30 as
        // a signed 64-bit value. Boost ceiling (67): scalarInput[0] = MHz.
        case 65:
        case 66:
        case 67: {
            if (!hasPrivilege(selector)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;
            if (arguments->scalarInputCount != 1) return kIOReturnBadArgument;
            const int64_t value = (int64_t)arguments->scalarInput[0];

            if (provider->controlLock) IOLockLock(provider->controlLock);
            int rc;
            if (selector == 65) {
                rc = (value < 0 || value > 0xFF) ? -2 : provider->setOcVid((uint32_t)value);
            } else if (selector == 66) {
                rc = (value < -30 || value > 30) ? -2 : provider->setCurveOptimizerAll((int8_t)value);
            } else {
                rc = (value < 0 || value > 0xFFFF) ? -2 : provider->setBoostLimit((uint32_t)value);
            }
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            switch (rc) {
                case 0:   break;
                case -1:
                case -11: return kIOReturnUnsupported;
                case -2:  return kIOReturnBadArgument;
                case -3:  return kIOReturnNotPermitted;
                case -4:  return kIOReturnNotReady;
                case -10: return kIOReturnTimeout;
                case -13: return kIOReturnBusy;
                default:  return kIOReturnError;
            }
            break;
        }

        // Curve Optimizer capability report (read-only, no privilege).
        // Scalar output: [0] = 1 when the kext will accept per-core CO writes
        //                 (the family has the command and the fuse core map
        //                 matches the OS), 0 when writes are fail-closed.
        // [1] = active SMU command ID for per-core CO (MP1 0x35 on Vermeer, else 0),
        // [2] = minimum safe offset (-30),
        // [3] = maximum safe offset (+30).
        // Single source of truth: the app renders its CO UI from this report
        // instead of re-implementing the family gate, so a future Zen 4/5 CO
        // payload only flips this switch in the kext — no app update needed.
        case 35: {
            arguments->scalarOutputCount = 4;
            arguments->scalarOutput[0] = (provider->smuMailboxSupported() &&
                                          provider->smuCurveOptimizerCmd() != 0) ? 1 : 0;
            arguments->scalarOutput[1] = provider->smuCurveOptimizerCmd();
            arguments->scalarOutput[2] = (uint64_t)(int64_t)-30;
            arguments->scalarOutput[3] = 30;

            break;
        }

        // Get CPPC Active Mode status and current EPP value
        case 23: {
            // Active only once the CPUs really run CPPC autonomous mode, and
            // the EPP they hold rather than the one last asked for.
            arguments->scalarOutputCount = 2;
            arguments->scalarOutput[0] = (provider->cppcActiveMode && provider->cppcEngaged) ? 1 : 0;
            arguments->scalarOutput[1] = provider->cppcEngaged ? provider->cppcAppliedEPP : provider->cppcEPPValue;

            break;
        }

        // Set CPPC Active Mode status
        case 24: {
            if (!hasPrivilege(24))
                return kIOReturnNotPrivileged;

            if (arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            if (!provider->cppcEppSupported())
                return kIOReturnUnsupported;

            // Turning it off writes EPP 0 (CPPC cannot be disabled before a
            // reset).
            if (provider->controlLock) IOLockLock(provider->controlLock);
            bool applied = provider->setCppcMode(arguments->scalarInput[0] == 1, provider->cppcEPPValue);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (!applied) return kIOReturnError;
            break;
        }

        // Set CPPC EPP Value
        case 25: {
            if (!hasPrivilege(25))
                return kIOReturnNotPrivileged;

            if (arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            if (!provider->cppcEppSupported())
                return kIOReturnUnsupported;
            if (arguments->scalarInput[0] > 0xFF)
                return kIOReturnBadArgument;

            // Asking for an EPP means wanting it applied, so it engages CPPC
            // too.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            bool applied = provider->setCppcMode(true, (uint8_t)arguments->scalarInput[0]);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (!applied) return kIOReturnError;
            break;
        }

        // CPPC performance range (read-only, no privilege, kext 3.41.0+).
        // Scalar output: [0] mechanism (0 none, 1 MSR, 2 ACPI), [1] lowest,
        // [2] lowest non-linear, [3] nominal, [4] highest perf (the fastest
        // core's), [5] min limit, [6] max limit (0 = the CPU's own bound),
        // [7] 1 while the limits are in force (CPPC autonomous mode engaged).
        // [1]..[4] are 0 until known: on ACPI CPPC a PCC read at the first
        // tick fills them (3.47.0+; before, the first one that engaged CPPC).
        case 68: {
            uint64_t highest = provider->cppcCapHighest;
            const uint32_t cpus = provider->totalNumberOfLogicalCores < CPUInfo::MaxCpus
                ? provider->totalNumberOfLogicalCores : CPUInfo::MaxCpus;
            if (highest != 0) {
                for (uint32_t i = 0; i < cpus; i++) {
                    if (provider->cppcHighestPerf_perCore[i] > highest) highest = provider->cppcHighestPerf_perCore[i];
                }
            }
            const uint64_t mechanism = provider->cppcMsrSupported ? 1 : (provider->acpiCppc.supported ? 2 : 0);
            // Both limits under controlLock, so the pair is one selector 69 wrote.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            const uint64_t minLimit = provider->cppcMinPerfLimit;
            const uint64_t maxLimit = provider->cppcMaxPerfLimit;
            if (provider->controlLock) IOLockUnlock(provider->controlLock);
            const uint64_t report[] = {
                mechanism,
                provider->cppcCapLowest,
                provider->cppcCapLowestNonlinear,
                provider->cppcCapNominal,
                highest,
                minLimit,
                maxLimit,
                (provider->cppcActiveMode && provider->cppcEngaged) ? 1ULL : 0ULL,
            };
            const uint32_t count = (uint32_t)(sizeof(report) / sizeof(report[0]));
            if (arguments->scalarOutputCount > count) arguments->scalarOutputCount = count;
            for (uint32_t i = 0; i < arguments->scalarOutputCount; i++) arguments->scalarOutput[i] = report[i];
            break;
        }

        // Set the CPPC performance range (privileged, kext 3.41.0+), Linux
        // amd-pstate's scaling_min_freq / scaling_max_freq in perf units.
        // scalarInput[0] = min perf, [1] = max perf, each 0..255, 0 = the
        // CPU's own bound. Every core clamps them to its CAP1 range. Applied
        // at once in CPPC autonomous mode, otherwise kept for when it starts.
        case 69: {
            if (!hasPrivilege(69)) return kIOReturnNotPrivileged;
            arguments->scalarOutputCount = 0;
            if (arguments->scalarInputCount != 2) return kIOReturnBadArgument;
            if (!provider->cppcEppSupported()) return kIOReturnUnsupported;
            const uint64_t minPerf = arguments->scalarInput[0];
            const uint64_t maxPerf = arguments->scalarInput[1];
            if (minPerf > 0xFF || maxPerf > 0xFF) return kIOReturnBadArgument;
            if (minPerf != 0 && maxPerf != 0 && minPerf > maxPerf) return kIOReturnBadArgument;

            // This client now owns the limits: its clientClose() lifts them.
            // Limits the CPU did not take leave the old ones and their owner.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            bool applied = provider->setCppcPerfLimits((uint8_t)minPerf, (uint8_t)maxPerf);
            const bool lifting = minPerf == 0 && maxPerf == 0;
            if (applied || lifting) provider->cppcLimitsOwner = lifting ? nullptr : (const void *)this;
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (!applied) return kIOReturnError;
            break;
        }

        // Get CPU profile info: architecture name + capability flags.
        // Structure output: cpuArchName (16 bytes) packed as chars,
        // followed by capability flags as uint64.
        // Flags bit layout:
        //   bit 0: pmDispatchAllowed
        //   bit 1: legacyPstateAllowed
        //   bit 2: supportsCPPC
        //   bit 3: eppApplied (selectors 24/25 reach the CPU)
        //   bit 4: CC6 idle can be switched on (selector 61)
        //   bits 5-7: reserved
        case 26: {
            arguments->scalarOutputCount = 0;

            uint32_t nameSize = 16;
            uint32_t flagsSize = sizeof(uint64_t);
            uint32_t requiredSize = nameSize + flagsSize;
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            char *dataOut = (char*) arguments->structureOutput;
            memset(dataOut, 0, maxLen);

            // Copy architecture name (first 16 bytes)
            uint32_t nameCopy = (maxLen < nameSize) ? maxLen : nameSize;
            if (nameCopy > 0) {
                strlcpy(dataOut, provider->cpuArchName, nameCopy);
            }

            // Pack capability flags into uint64 after the name
            if (maxLen >= nameSize + flagsSize) {
                uint64_t flags = 0;
                if (provider->pmDispatchAllowed)    flags |= (1ULL << 0);
                if (provider->legacyPstateAllowed)  flags |= (1ULL << 1);
                if (provider->supportsCPPC)         flags |= (1ULL << 2);
                if (provider->cppcEppSupported())  flags |= (1ULL << 3);
                if (provider->c6IdleSupported())    flags |= (1ULL << 4);
                memcpy(dataOut + nameSize, &flags, flagsSize);
            }

            break;
        }

        // Get GPU count
        case 27: {
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->getGPUCount();
            break;
        }

        // Get GPU temperatures (integer degrees Celsius)
        // Structure output: array of UInt16 in integer degrees Celsius, one per GPU
        case 28: {
            arguments->scalarOutputCount = 0;
            uint32_t gpuCountLocal = provider->getGPUCount();
            uint32_t requiredSize = gpuCountLocal * sizeof(UInt16);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            UInt16 *dataOut = (UInt16*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(UInt16) < gpuCountLocal) ? (maxLen / sizeof(UInt16)) : gpuCountLocal;

            // Never emit an uninitialized element. gpuTemperatures[]
            // is zero-initialized and refreshed by the provider's command-gate
            // Timer, so a plain cached copy is always fully defined
            // (no live per-GPU MMIO from the caller's thread either).
            for (uint32_t i = 0; i < copyCount; i++) {
                dataOut[i] = (i < gpuCountLocal) ? provider->gpuTemperatures[i] : 0;
            }
            break;
        }

        // Get GPU powers (watts as float)
        // Structure output: array of float, one per GPU
        case 29: {
            arguments->scalarOutputCount = 0;
            uint32_t gpuCountLocal = provider->getGPUCount();
            uint32_t requiredSize = gpuCountLocal * sizeof(float);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            float *dataOut = (float*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(float) < gpuCountLocal) ? (maxLen / sizeof(float)) : gpuCountLocal;

            // See case 28 — cached, always-initialized copy.
            for (uint32_t i = 0; i < copyCount; i++) {
                dataOut[i] = (i < gpuCountLocal) ? provider->gpuPowers[i] : 0.0f;
            }
            break;
        }

        // Package C6 residency, cumulative microseconds. Zen has no such
        // counter (MSR C001_0296 is the C-state configuration register, not
        // a residency count), so this reports 0, which the app reads as
        // "no counter". Kept for ABI compatibility.
        case 31: {
            arguments->scalarOutputCount = 0;

            uint32_t requiredSize = sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = 0;
            }
            break;
        }

        // Per-CPU idle residency (%), one UInt16 per logical CPU. Since kext
        // 3.36.0 the figure is 100 - C0 share, measured as MPERF against the
        // TSC over the last main-timer window (idlePercent_perCpu), which
        // works on every Zen family. Before, and as a fallback until the
        // first window closes, it is the share of the pmRyzen accounting
        // window spent in the idle loop (pmAMDRyzen.c eff_idleaccd /
        // eff_timeaccd), which only counts where this driver owns the idle
        // loop (Zen 1/2). Neither is a hardware C6 counter: idle here is any
        // non-C0 state. Read-only; the counters are per-CPU.
        case 32: {
            arguments->scalarOutputCount = 0;
            uint32_t n = pmRyzen_num_logi;
            if (n > XNU_MAX_CPU) n = XNU_MAX_CPU;
            if (n == 0) return kIOReturnNoDevice;

            uint32_t requiredSize = n * sizeof(UInt16);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            UInt16 *dataOut = (UInt16*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(UInt16) < n) ? (maxLen / sizeof(UInt16)) : n;

            const bool mperfReady = provider->idleResidencySampled;
            for (uint32_t c = 0; c < copyCount; c++) {
                if (mperfReady && c < CPUInfo::MaxCpus) {
                    dataOut[c] = provider->idlePercent_perCpu[c];
                    continue;
                }
                pmProcessor_t *p = pmRyzen_get_processor(c);
                if (!p) { dataOut[c] = 0; continue; }
                uint64_t idle = p->eff_idleaccd;
                uint64_t tot  = p->eff_timeaccd;
                dataOut[c] = (tot > 0) ? (UInt16)((idle * 100) / tot) : 0;
            }
            break;
        }

        // SVI2 voltage telemetry (read-only, no privilege, kext 3.36.0+):
        // [0] = 1 when this silicon has a known SVI2 plane layout (family
        //       17h, family 19h up to model 0x5F); 0 on SVI3 parts (Zen 4/5),
        //       where every other field is 0,
        // [1] = core plane reading trusted, [2] = core voltage in mV,
        // [3] = SoC plane reading trusted,  [4] = SoC voltage in mV,
        // [5] = raw TFN word (SMN 0x5A008), [6] = raw core plane word,
        // [7] = raw SoC plane word.
        // Served from the sensor timer's cache: no SMN traffic on the
        // caller's thread.
        case 59: {
            arguments->scalarOutputCount = 8;
            arguments->scalarOutput[0] = provider->svi.supported ? 1 : 0;
            arguments->scalarOutput[1] = provider->sviCoreValid ? 1 : 0;
            arguments->scalarOutput[2] = provider->sviCoreValid ? provider->sviCoreMillivolts : 0;
            arguments->scalarOutput[3] = provider->sviSocValid ? 1 : 0;
            arguments->scalarOutput[4] = provider->sviSocValid ? provider->sviSocMillivolts : 0;
            arguments->scalarOutput[5] = provider->sviTfnRaw;
            arguments->scalarOutput[6] = provider->sviCoreRaw;
            arguments->scalarOutput[7] = provider->sviSocRaw;
            break;
        }

        // Per-core power in watts (kext 3.37.0+): one float per physical
        // core, indexed like selector 2; [0] scalar = core count. Cache
        // only, refreshed by the main timer rendezvous from
        // CORE_ENERGY_STAT. A core whose counter has not closed a window
        // yet reads 0.
        case 60: {
            uint32_t numPhyCores = provider->totalNumberOfPhysicalCores;
            if (numPhyCores > CPUInfo::MaxCpus) numPhyCores = CPUInfo::MaxCpus;
            if (numPhyCores == 0) return kIOReturnNoDevice;

            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = numPhyCores;

            uint32_t requiredSize = numPhyCores * sizeof(float);
            if (arguments->structureOutputSize < requiredSize || !arguments->structureOutput)
                return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            float *dataOut = (float *)arguments->structureOutput;
            for (uint32_t i = 0; i < numPhyCores; i++) {
                dataOut[i] = provider->corePowerW_perCore[i];
            }
            break;
        }

        // Per-core instruction-retired delta (IPC input),
        // one UInt32 per logical core. instructionDelta_perCore is refreshed by
        // the provider timer (updateInstructionDelta, MSR PERF_IRPC); this
        // selector only exports the latest window. Read-only, additive (ABI-safe).
        case 33: {
            arguments->scalarOutputCount = 0;
            uint32_t n = provider->totalNumberOfLogicalCores;
            if (n > CPUInfo::MaxCpus) n = CPUInfo::MaxCpus;
            if (n == 0) return kIOReturnNoDevice;

            uint32_t requiredSize = n * sizeof(UInt32);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            UInt32 *dataOut = (UInt32*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(UInt32) < n) ? (maxLen / sizeof(UInt32)) : n;

            for (uint32_t c = 0; c < copyCount; c++) {
                uint64_t delta = (c < CPUInfo::MaxCpus) ? provider->instructionDelta_perCore[c] : 0;
                dataOut[c] = delta > UINT32_MAX ? UINT32_MAX : (UInt32)delta;
            }
            break;
        }

        // Get GPU capabilities bitmask per GPU
        // Structure output: array of uint64, one per GPU
        // Bit 0: supports power reading
        case 30: {
            arguments->scalarOutputCount = 0;
            uint32_t gpuCountLocal = provider->getGPUCount();
            uint32_t requiredSize = gpuCountLocal * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t copyCount = (maxLen / sizeof(uint64_t) < gpuCountLocal) ? (maxLen / sizeof(uint64_t)) : gpuCountLocal;

            for (uint32_t i = 0; i < copyCount; i++) {
                uint64_t caps = 0;
                if (provider->gpuSupportsPower(i)) caps |= (1ULL << 0);
                dataOut[i] = caps;
            }
            break;
        }

        //Try load SMC driver
        case 90: {
            // Since kext 3.36.0 the provider probes the Super I/O at start, so
            // this normally returns the chip it already drives. The re-probe
            // below only runs when that probe found nothing; it stays
            // unprivileged so the read-only fan list keeps working, but
            // clearing the NCT67XX I/O-space lock or writing the IT86XXE
            // 16-bit counter register is reserved for privileged callers —
            // hasPrivilege(90, true) checks quietly so unprivileged
            // monitoring does not spam DENIED in the kernel log.
            bool allowUnlock = hasPrivilege(90, true);

            arguments->scalarOutputCount = 0;
            uint32_t requiredSize = 2 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            // Snapshot under superIOLock (audit R-1). initSuperIO also takes the lock
            // (non-recursive) so we must not hold it across that call.
            if (provider->superIOLock) {
                IOLockLock(provider->superIOLock);
                if (provider->superIO != nullptr) {
                    if (maxLen >= sizeof(uint64_t)) {
                        dataOut[0] = (uint64_t)(1);
                    }
                    if (maxLen >= 2 * sizeof(uint64_t)) {
                        dataOut[1] = (uint64_t)(provider->savedSMCChipIntel);
                    }
                    IOLockUnlock(provider->superIOLock);
                    break;
                }
                IOLockUnlock(provider->superIOLock);
            }

            uint16_t ci = 0;
            bool found = provider->initSuperIO(&ci, allowUnlock);

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = (uint64_t)(found ? 1 : 0);
            }
            if (maxLen >= 2 * sizeof(uint64_t)) {
                dataOut[1] = (uint64_t)(ci);
            }

            break;
        }

        //SMC load number of fans
        case 91: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            uint32_t requiredSize = 1 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (maxLen < requiredSize) return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            uint32_t numFans = (uint32_t)provider->superIO->getNumberOfFans();
            IOLockUnlock(provider->superIOLock);

            if (maxLen >= sizeof(uint64_t)) {
                dataOut[0] = (uint64_t)numFans;
            }
            break;
        }

        //SMC load readable desc for fan
        case 92: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 0;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            uint32_t maxLen = arguments->structureOutputSize;
            if (!arguments->structureOutput || maxLen == 0) {
                arguments->structureOutputSize = 0;
                return kIOReturnBadArgument;
            }

            char *dataOut = (char*) arguments->structureOutput;
            char localBuf[64] = {0};

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            const char *str = provider->superIO->getReadableStringForFan((int)arguments->scalarInput[0]);
            if (!str) {
                str = "";
            }
            // Copy under lock so the SuperIO object cannot be deleted mid-read.
            strlcpy(localBuf, str, sizeof(localBuf));
            IOLockUnlock(provider->superIOLock);

            strlcpy(dataOut, localBuf, maxLen);
            arguments->structureOutputSize = (uint32_t)strlen(dataOut);

            break;
        }

        //SMC fan rpms
        case 93: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t maxLen = arguments->structureOutputSize;

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }

            uint32_t numFans = (uint32_t)provider->superIO->getNumberOfFans();
            uint32_t requiredSize = numFans * sizeof(uint64_t);
            // Reject undersized output buffer to prevent uninitialized kernel memory leak
            if (maxLen < requiredSize) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnBadArgument;
            }
            arguments->structureOutputSize = requiredSize;

            // Tachometers come from the shared cache, re-read at most once a
            // second (the sensor timer usually did it already).
            provider->refreshFanTelemetryIfStale();
            uint32_t copyCount = (maxLen / sizeof(uint64_t) < numFans) ? (maxLen / sizeof(uint64_t)) : numFans;
            for (uint32_t i = 0; i < copyCount; i++) {
                dataOut[i] = provider->superIO->getRPMForFan((int)i);
            }
            IOLockUnlock(provider->superIOLock);

            break;
        }

        //SMC fan throttles and control mode
        case 94: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            if (!arguments->structureOutput) {
                return kIOReturnBadArgument;
            }

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t maxLen = arguments->structureOutputSize;

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }

            uint32_t numFans = (uint32_t)provider->superIO->getNumberOfFans();
            uint32_t requiredSize = numFans * sizeof(uint64_t);
            // Reject undersized output buffer to prevent uninitialized kernel memory leak
            if (maxLen < requiredSize) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnBadArgument;
            }
            arguments->structureOutputSize = requiredSize;

            // Same shared cache as selector 93: tachometers and duty estimate
            // are refreshed together, at most once a second.
            provider->refreshFanTelemetryIfStale();
            // One uint64_t per fan: bits 15:8 throttle, bit 2 input not
            // wired on this board (3.43.0; the app leaves the fan out, its
            // index keeps its slot), bit 1 tachometer reading trusted (the
            // driver holds the last good RPM otherwise), bit 0 BIOS auto
            // control. All other bits are zero.
            uint32_t copyCount = (maxLen / sizeof(uint64_t) < numFans) ? (maxLen / sizeof(uint64_t)) : numFans;
            for (uint32_t i = 0; i < copyCount; i++) {
                int fan = (int)i;
                dataOut[i] = (uint64_t)provider->superIO->getFanThrottle(fan) << 8
                           | (provider->superIO->isFanPresent(fan) ? 0u : 0x4u)
                           | (provider->superIO->getFanRPMValid(fan) ? 0x2u : 0u)
                           | (provider->superIO->getFanAutoControlMode(fan) ? 0x1u : 0u);
            }
            IOLockUnlock(provider->superIOLock);

            break;
        }

        //SMC fan override control
        case 95: {
            if(!hasPrivilege(95))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 2)
                return kIOReturnBadArgument;

            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            // Range-check before narrowing: a truncating cast would turn
            // fan 2^32 into fan 0 and duty 256 into 0 (a stopped fan).
            if (arguments->scalarInput[0] >= AMDRyzenCPUPowerManagement::kMAX_FANS || arguments->scalarInput[1] > 0xFF)
                return kIOReturnBadArgument;
            int fanSel = (int)arguments->scalarInput[0];
            uint8_t pwm = (uint8_t)arguments->scalarInput[1];

            // Manual writes honour the same emergency thermal guard as curve
            // mode (kTHERMAL_GUARD_TEMP_C -> kTHERMAL_GUARD_PWM), judged on the
            // package temperature the work loop caches; an aligned float read
            // is atomic on x86, which is all a clamp floor needs.
            if (provider->PACKAGE_TEMPERATURE_perPackage[0] >= kTHERMAL_GUARD_TEMP_C
                && pwm < kTHERMAL_GUARD_PWM) {
                pwm = kTHERMAL_GUARD_PWM;
            }

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            if (fanSel < 0 || fanSel >= provider->superIO->getNumberOfFans()) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnBadArgument;
            }
            if (provider->superIO->isFanControlReadOnly()) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnUnsupported;
            }
            // Off its curve, or the next curve tick would write over the duty.
            provider->fanToCurveMap[fanSel] = -1;
            // A duty too low to start a stopped rotor is raised there.
            provider->fanHandover.setManualDuty(*provider->superIO, fanSel, pwm);
            provider->fanOwner[fanSel] = (const void *)this;
            fModifiedFanControl = true;
            IOLockUnlock(provider->superIOLock);

            break;
        }

        //SMC fan default control
        case 96: {
            if(!hasPrivilege(96))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            // Range-check before narrowing: a truncating cast would turn
            // fan 2^32 into fan 0.
            if (arguments->scalarInput[0] >= AMDRyzenCPUPowerManagement::kMAX_FANS)
                return kIOReturnBadArgument;
            int fanSel = (int)arguments->scalarInput[0];

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            if (fanSel < 0 || fanSel >= provider->superIO->getNumberOfFans()) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnBadArgument;
            }
            provider->fanToCurveMap[fanSel] = -1;
            provider->fanHandover.forget(fanSel);
            provider->superIO->setDefaultFanControl(fanSel);
            provider->fanOwner[fanSel] = (const void *)this;
            fModifiedFanControl = true;
            IOLockUnlock(provider->superIOLock);

            break;
        }

        //SMC Secret Undocumented feature (⁎⁍̴̛ᴗ⁍̴̛⁎) - Capped at 80% PWM (0xC8) for hardware safety
        case 97: {
            if(!hasPrivilege(97))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            if (arguments->scalarInput[0] && provider->superIO->isFanControlReadOnly()) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnUnsupported;
            }
            int numFan = provider->superIO->getNumberOfFans();
            for (int i = 0; i < numFan; i++) {
                provider->fanToCurveMap[i] = -1;
                if(arguments->scalarInput[0]) {
                    provider->fanHandover.setManualDuty(*provider->superIO, i, 0xC8);
                } else {
                    provider->fanHandover.forget(i);
                    provider->superIO->setDefaultFanControl(i);
                }
                provider->fanOwner[i] = (const void *)this;
            }
            fModifiedFanControl = true;
            IOLockUnlock(provider->superIOLock);

            break;
        }

        // Read raw SuperIO register
        case 98: {
            if (!provider || !provider->superIOLock)
                return kIOReturnNoDevice;

            // A "read" still writes the register index into the
            // chip (bank select / index outb) and can hit EC registers, so an
            // unprivileged caller must not drive it — it would race the kext's
            // own fan-control sequences. Mirror the write gate of case 99.
            if (!hasPrivilege(98))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            // Range-check before narrowing: a truncating cast would turn
            // register 0x10000 into register 0.
            if (arguments->scalarInput[0] > UINT16_MAX)
                return kIOReturnBadArgument;
            uint16_t reg = (uint16_t)arguments->scalarInput[0];
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t maxLen = arguments->structureOutputSize;

            if (!arguments->structureOutput || maxLen < sizeof(uint64_t))
                return kIOReturnBadArgument;

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            uint8_t val = provider->superIO->readReg(reg);
            IOLockUnlock(provider->superIOLock);

            dataOut[0] = val;
            arguments->structureOutputSize = sizeof(uint64_t);
            break;
        }

        // Write raw SuperIO register
        case 99: {
            if (!provider || !provider->superIOLock)
                return kIOReturnNoDevice;

            if(!hasPrivilege(99))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 2)
                return kIOReturnBadArgument;

            // Range-check before narrowing, as in case 98.
            if (arguments->scalarInput[0] > UINT16_MAX || arguments->scalarInput[1] > UINT8_MAX)
                return kIOReturnBadArgument;
            uint16_t reg = (uint16_t)arguments->scalarInput[0];
            uint8_t val = (uint8_t)arguments->scalarInput[1];

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            provider->superIO->writeReg(reg, val);
            IOLockUnlock(provider->superIOLock);

            break;
        }

        // Update fan curve LUT and parameters
        case 101: {
            if(!provider)
                return kIOReturnNoDevice;
            if(!provider->superIOLock)
                return kIOReturnNoDevice;

            if(!hasPrivilege(101))
                return kIOReturnNotPrivileged;

            #pragma pack(push, 1)
            struct FanCurveInput {
                uint32_t curveIndex;
                uint32_t sourceSensor;
                uint32_t hysteresis;
                uint32_t rampRate;
                uint8_t lut[256];
            };
            #pragma pack(pop)

            if (!arguments->structureInput || arguments->structureInputSize != sizeof(FanCurveInput)) {
                return kIOReturnBadArgument;
            }

            const FanCurveInput *input = (const FanCurveInput*) arguments->structureInput;
            uint32_t idx = input->curveIndex;
            // Range-check before narrowing: a truncating cast would turn
            // sensor 257 into the GPU, a hysteresis of 256 into none and a
            // ramp rate of 257 into the slowest one.
            if (idx >= MAX_FAN_CURVES || input->sourceSensor > 1) {
                return kIOReturnBadArgument;
            }

            const uint8_t hyst = input->hysteresis > 10 ? 10 : (uint8_t)input->hysteresis;
            const uint8_t ramp = input->rampRate < 1 ? 1 : input->rampRate > 100 ? 100 : (uint8_t)input->rampRate;

            IOLockLock(provider->superIOLock);
            provider->fanCurves[idx].sourceSensor = (uint8_t)input->sourceSensor;
            provider->fanCurves[idx].hysteresis   = hyst;
            provider->fanCurves[idx].rampRate     = ramp;
            memcpy(provider->fanCurves[idx].lut, input->lut, 256);
            int fanCount = provider->superIO ? provider->superIO->getNumberOfFans() : 0;
            // A fan on this curve stays with the program that put it there:
            // taken here, it would go back to the BIOS when this one closes.
            for (int i = 0; i < fanCount; i++) {
                if (provider->fanToCurveMap[i] == (int8_t)idx && !provider->fanOwner[i]) provider->fanOwner[i] = (const void *)this;
            }
            fModifiedFanControl = true;
            IOLockUnlock(provider->superIOLock);

            break;
        }

        // Map physical fan to curve
        case 102: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(102))
                return kIOReturnNotPrivileged;

            if (arguments->scalarInputCount != 2) {
                return kIOReturnBadArgument;
            }

            // Range-check before narrowing: a truncating cast would turn
            // fan 2^32 + 3 into fan 3. Auto is -1 in all 64 bits.
            const uint64_t fan = arguments->scalarInput[0];
            const int64_t curve = (int64_t)arguments->scalarInput[1];
            if (fan >= AMDRyzenCPUPowerManagement::kMAX_FANS || curve < -1 || curve >= MAX_FAN_CURVES) {
                return kIOReturnBadArgument;
            }
            const int fanIdx = (int)fan;
            const int curveIdx = (int)curve;
            if (!provider->superIOLock) {
                return kIOReturnNoDevice;
            }

            IOLockLock(provider->superIOLock);
            if (provider->superIO && fanIdx >= provider->superIO->getNumberOfFans()) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnBadArgument;
            }
            // A read-only chip's fans stay with the BIOS: Auto is the only
            // mapping it takes.
            if (curveIdx != -1 && provider->superIO && provider->superIO->isFanControlReadOnly()) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnUnsupported;
            }
            provider->fanToCurveMap[fanIdx] = (int8_t)curveIdx;
            provider->fanOwner[fanIdx] = (const void *)this;
            provider->fanHandover.forget(fanIdx);
            // Whatever the fan held (a manual duty, another curve), the next
            // curve tick writes it.
            provider->lastPWMAssertMs[fanIdx] = 0;
            // If mapping to Auto, restore default fan control
            if (curveIdx == -1 && provider->superIO) {
                provider->superIO->setDefaultFanControl(fanIdx);
            }
            fModifiedFanControl = true;
            IOLockUnlock(provider->superIOLock);

            break;
        }

        // Set GPU temperature (used by the app for fan-curve source).
        // Privilege required: root or boot-arg -amdpnopchk.
        // Process-name authorization was removed.
        // The menu-bar process should run with -amdpnopchk or as root.
        // Temperature is clamped to a safe [0, 120] °C range to prevent abuse.
        case 103: {
            if(!provider)
                return kIOReturnNoDevice;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            if (!hasPrivilege(103))
                return kIOReturnNotPrivileged;

            float t = (float)arguments->scalarInput[0];
            if (t < 0.0f) t = 0.0f;
            if (t > 120.0f) t = 120.0f;
            if (provider->controlLock) {
                IOLockLock(provider->controlLock);
                provider->setGPUTemp(t);
                provider->gpuTempOwner = (const void *)this;
                IOLockUnlock(provider->controlLock);
            } else {
                provider->setGPUTemp(t);
                provider->gpuTempOwner = (const void *)this;
            }

            break;
        }

        // Board voltages (3.44.0): what the Super I/O offers. Three
        // uint64_t: [0] number of analog inputs (0 without a chip or
        // without inputs), [1] the chip id (as selector 90), [2] the chip's
        // ADC step in units of 10 uV. Read only, no privilege.
        case 104: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 0;
            uint32_t requiredSize = 3 * sizeof(uint64_t);
            uint32_t maxLen = arguments->structureOutputSize;
            if (!arguments->structureOutput || maxLen < requiredSize)
                return kIOReturnBadArgument;
            arguments->structureOutputSize = requiredSize;

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            IOLockLock(provider->superIOLock);
            if (provider->superIO) {
                dataOut[0] = (uint64_t)provider->superIO->getNumberOfVoltages();
                dataOut[1] = (uint64_t)provider->savedSMCChipIntel;
                dataOut[2] = (uint64_t)provider->superIO->getVoltageStep();
            } else {
                dataOut[0] = 0;
                dataOut[1] = 0;
                dataOut[2] = 0;
            }
            IOLockUnlock(provider->superIOLock);
            break;
        }

        // Board voltages: one uint64_t per input. Bits 15:0 the raw ADC
        // code, bit 16 the code is a real read, bit 17 the input is present
        // (enabled by the chip's configuration), bit 18 the chip divides it
        // by two internally (volts = 2 x code x step). The analog inputs are
        // read in the once-a-second Super I/O pass, and only while this
        // selector keeps being called: the first call after a pause asks the
        // pass to run now, so the reply carries a fresh sample.
        case 105: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;
            if (!arguments->structureOutput)
                return kIOReturnBadArgument;

            arguments->scalarOutputCount = 0;
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            uint32_t maxLen = arguments->structureOutputSize;

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            uint32_t count = (uint32_t)provider->superIO->getNumberOfVoltages();
            uint32_t requiredSize = count * sizeof(uint64_t);
            // Reject undersized output buffer to prevent uninitialized kernel memory leak
            if (count == 0 || maxLen < requiredSize) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnBadArgument;
            }
            arguments->structureOutputSize = requiredSize;

            uint64_t nowMs = getCurrentTimeNs() / 1000000;
            const bool stale = provider->voltageLastMs == 0
                || nowMs - provider->voltageLastMs > 2 * AMDRyzenCPUPowerManagement::kFAN_TELEMETRY_MIN_INTERVAL_MS;
            provider->voltageDemandMs = nowMs;
            if (stale) provider->fanTelemetryLastMs = 0;
            provider->refreshFanTelemetryIfStale();
            for (uint32_t i = 0; i < count; i++) {
                int input = (int)i;
                dataOut[i] = (uint64_t)provider->superIO->getVoltageCode(input)
                           | (uint64_t)provider->superIO->getVoltageFlags(input) << 16;
            }
            IOLockUnlock(provider->superIOLock);
            break;
        }

        // Board voltages: the chip's own name for input N (scalar 0).
        case 106: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 0;
            if (arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            uint32_t maxLen = arguments->structureOutputSize;
            if (!arguments->structureOutput || maxLen == 0) {
                arguments->structureOutputSize = 0;
                return kIOReturnBadArgument;
            }

            char *dataOut = (char*) arguments->structureOutput;
            char localBuf[16] = {0};

            IOLockLock(provider->superIOLock);
            if (!provider->superIO) {
                IOLockUnlock(provider->superIOLock);
                return kIOReturnNoDevice;
            }
            strlcpy(localBuf, provider->superIO->getVoltageName((int)arguments->scalarInput[0]), sizeof(localBuf));
            IOLockUnlock(provider->superIOLock);

            strlcpy(dataOut, localBuf, maxLen);
            arguments->structureOutputSize = (uint32_t)strlen(dataOut);
            break;
        }

        // Board temperatures (3.47.0): the Super I/O's temperature inputs,
        // read only, no privilege. 24 bytes for each: the chip's name for the
        // input (16 bytes, zero-terminated), its temperature in degrees
        // Celsius (uint32, 0 = no reading) and what it is (uint32: 1 CPU,
        // 2 motherboard, 0 not known). At most kBOARD_TEMP_INTERVAL_MS old.
        case 107: {
            if (!provider->superIOLock)
                return kIOReturnNoDevice;

            struct BoardTemperature {
                char name[16];
                uint32_t celsius;
                uint32_t role;
            };
            static_assert(sizeof(BoardTemperature) == 24, "selector 107 layout");
            arguments->scalarOutputCount = 0;
            const uint32_t maxLen = arguments->structureOutputSize;

            IOLockLock(provider->superIOLock);
            const uint32_t count = provider->superIO ? (uint32_t)provider->superIO->getNumberOfTemperatures() : 0;
            const uint32_t requiredSize = count * (uint32_t)sizeof(BoardTemperature);
            if (count == 0 || !arguments->structureOutput || maxLen < requiredSize) {
                IOLockUnlock(provider->superIOLock);
                return count == 0 ? kIOReturnNoDevice : kIOReturnBadArgument;
            }
            arguments->structureOutputSize = requiredSize;
            BoardTemperature *dataOut = (BoardTemperature *)arguments->structureOutput;
            bzero(dataOut, requiredSize);
            for (uint32_t i = 0; i < count; i++) {
                strlcpy(dataOut[i].name, provider->superIO->getTemperatureName((int)i), sizeof(dataOut[i].name));
                dataOut[i].celsius = provider->superIO->getTemperature((int)i);
                dataOut[i].role = provider->superIO->getTemperatureRole((int)i);
            }
            IOLockUnlock(provider->superIOLock);
            break;
        }

        // Sensors of the board's embedded controller (3.48.0), read only, no
        // privilege: the AIO pump first, then CPU current, VRM, chipset,
        // T_Sensor, water in, water out and water flow. 32 bytes for each: its
        // name (16 bytes, zero-terminated), the value (int32), its unit
        // (uint32: 1 C, 2 rpm, 3 A, 4 flow, whose unit the firmware does not
        // state), its status (uint32: 0 no reading, 1 valid, 2 reads 0 and
        // has not turned since boot) and its age in ms (uint32, 0xFFFFFFFF
        // never read). Scalar 0: 1 reading, 2 switched off by -amdnoec, 3 the
        // firmware does not have the methods, 4 the controller went silent.
        // kIOReturnNoDevice on every board that is not in the driver's list.
        // The answer never waits for the controller: the first call only
        // starts it, and it stops 10 s after the last. Ask once in 2 s.
        case 108: {
            AMDRyzenCPUPowerManagement::BoardECReading readings[AsusEC::kCOUNT];
            const uint32_t state = provider->copyBoardEC(readings);
            if (state == AMDRyzenCPUPowerManagement::kBOARD_EC_NONE)
                return kIOReturnNoDevice;
            if (!arguments->structureOutput || arguments->structureOutputSize < sizeof(readings))
                return kIOReturnBadArgument;
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = state;
            arguments->structureOutputSize = sizeof(readings);
            memcpy(arguments->structureOutput, readings, sizeof(readings));
            break;
        }

        // Why the chipset last reset the machine or cut its power, read only,
        // no privilege. Scalar 0: the FCH's S5_RESET_STATUS register as the
        // driver found it when it started. Its bits stay until they are
        // written, which this driver never does, so one can be left from an
        // earlier restart. The main ones: 0 and 9 overheating, 1 power button
        // held for 4 s, 16 reset button, 17 to 21 restart by software, 25
        // watchdog, 27 uncorrected error. kIOReturnNoDevice when it was not
        // read: another processor family, a virtual machine, no answer.
        case 109: {
            if (!provider->resetStatusRead)
                return kIOReturnNoDevice;
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->resetStatus;
            arguments->structureOutputSize = 0;
            break;
        }

        // Get Curve Optimizer offsets
        case 110: {
            if(!provider)
                return kIOReturnNoDevice;

            uint32_t requiredSize = CPUInfo::MaxCpus;
            uint32_t maxLen = arguments->structureOutputSize;
            // Never report more than the caller's buffer holds (see "Output buffers").
            arguments->structureOutputSize = (maxLen < requiredSize) ? maxLen : requiredSize;

            if (!arguments->structureOutput || maxLen < requiredSize) {
                return kIOReturnBadArgument;
            }

            // Under controlLock so a read never interleaves with a selector 111 write.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            memcpy(arguments->structureOutput, provider->curveOptimizerOffsets, requiredSize);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);
            break;
        }

        // Set Curve Optimizer offset
        case 111: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(111))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 2)
                return kIOReturnBadArgument;

            // Range-check before narrowing: core 256 would become core 0, and
            // offset 200 would wrap to -56. The offset arrives sign-extended
            // (the app sends Int64 bit patterns); setCurveOptimizer's own
            // bounds are -30..+30.
            const int64_t offsetIn = (int64_t)arguments->scalarInput[1];
            if (arguments->scalarInput[0] >= provider->totalNumberOfPhysicalCores
                || arguments->scalarInput[0] >= CPUInfo::MaxCpus
                || offsetIn < -30 || offsetIn > 30)
                return kIOReturnBadArgument;
            uint8_t core = (uint8_t)arguments->scalarInput[0];
            int8_t offset = (int8_t)offsetIn;

            // controlLock serializes every SMU write path (selectors 10, 24,
            // 25, 41, 42, 46, 50); the thermal check and the cache update in
            // setCurveOptimizer must not interleave with them.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            int rc = provider->setCurveOptimizer(core, offset);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);
            if (rc < 0) {
                // Map setCurveOptimizer error codes to IOReturn values.
                // -1 unsupported, -2/-3 bad args, -4 not ready,
                // -10 SMU timeout, -11 unknown SMU command, -12 SMU rejected, -13 SMU busy.
                if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                if (rc == -2 || rc == -3) return kIOReturnBadArgument;
                if (rc == -12) return kIOReturnNotPermitted;
                if (rc == -4) return kIOReturnNotReady;
                if (rc == -10) return kIOReturnTimeout;
                if (rc == -13) return kIOReturnBusy;
                return kIOReturnError;
            }
            break;
        }

        // ---- Precision Boost Overdrive limits + scalar (family command set) ----
        // Read-only selectors 36-39 report the last successfully-programmed
        // values plus the PBO capability; write selectors 41-42 program new
        // limits and are root/-amdpnopchk only.

        // Get PBO limits cache (mW / mA / mA) — last set this boot, 0 = never.
        case 36: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 3;
            arguments->scalarOutput[0] = provider->pboPPTMilliwatts;
            arguments->scalarOutput[1] = provider->pboTDCMilliamps;
            arguments->scalarOutput[2] = provider->pboEDCMilliamps;

            break;
        }

        // Get PBO scalar cache (%x100 — 200 means 2x), 0 = never set.
        case 37: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->pboScalarPercentX100;

            break;
        }

        // Get PBO capability: [0] power limits writable (selector 41),
        // [1..3] reserved 0. Selector 62 reports every SMU feature.
        case 38: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 4;
            arguments->scalarOutput[0] = (provider->smuPptLimitsSupported() ||
                                          provider->smuApuLimitsSupported()) ? 1 : 0;
            arguments->scalarOutput[1] = 0;
            arguments->scalarOutput[2] = 0;
            arguments->scalarOutput[3] = 0;

            break;
        }

        // Get PBO scalar capability: [0] supported, [1] min %x100 (100), [2] max %x100 (1000).
        case 39: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 3;
            arguments->scalarOutput[0] = provider->smuScalarSupported() ? 1 : 0;
            arguments->scalarOutput[1] = 100;   // 1x
            arguments->scalarOutput[2] = 1000;  // 10x — matches Ryzen Master range

            break;
        }

        // Get boost telemetry snapshot: [0] = max boost frequency in MHz
        // (RSMU 0x6E), [1] = raw GetFastestCoreOfSocket word (RSMU 0x59 —
        // decoded app-side in AMDSmuBoost where it is unit-testable),
        // [2] = 1 once the timer has populated the caches this boot.
        // Read-only: served from the command-gate timer cache, never a live
        // SMU read on a user thread.
        case 43: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 3;
            arguments->scalarOutput[0] = provider->smuMaxBoostFreqMHz;
            arguments->scalarOutput[1] = provider->smuFastestCoreRaw;
            arguments->scalarOutput[2] = (provider->smuMaxBoostFreqMHz != 0 ||
                                          provider->smuFastestCoreRaw != 0) ? 1 : 0;

            break;
        }

        // Get ProcessorParameters bitfield: [0] = raw 0x6F response word
        // (bit 0 IsOverclockable, bit 1 PBO support — decode lives app-side in
        // AMDSmuParameters), [1] = 1 once the timer command gate has read the
        // command successfully this boot (a real 0-bitfield is a valid answer,
        // so "polled" must be distinct from the value). Read-only: served from
        // The timer cache, never a live SMU read on a user thread.
        case 44: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 2;
            arguments->scalarOutput[0] = provider->smuProcessorParametersRaw;
            arguments->scalarOutput[1] = provider->smuProcParamsPolled ? 1 : 0;

            break;
        }

        // Get cHTC limit cache: [0] = the last value successfully
        // programmed via SMU 0x56 this boot in °C (0 = never set — the SMU has
        // no read command for cHTC; the kext caches on write success).
        // Read-only, no SMU traffic.
        case 45: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = provider->smuCHTCLimitCelsius;

            break;
        }

        // Set cHTC thermal limit (privileged): [0] = target in °C, valid
        // window 40..95 (0x56 Arg0 = degrees Celsius). Privilege required,
        // same as the PBO limits; the provider enforces the command-set gate.
        case 46: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(46))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            uint32_t celsius = (uint32_t)arguments->scalarInput[0];

            // Safety window: below 40 °C the limit could engage before the
            // package even warms up, and nothing in the Ryzen Master range
            // asks for more than 95 °C (the Tjmax of AM4 and AM5 desktop parts).
            if (celsius < 40 || celsius > 95)
                return kIOReturnBadArgument;

            if (!provider->smuTctlSupported())
                return kIOReturnUnsupported;

            if (provider->controlLock) IOLockLock(provider->controlLock);
            int rc = provider->setCHTCLimit(celsius);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (rc < 0) {
                if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                if (rc == -4) return kIOReturnNotReady;
                if (rc == -10) return kIOReturnTimeout;
                if (rc == -13) return kIOReturnBusy;
                return kIOReturnError;
            }
            break;
        }

        // Get SMU firmware version: [0] = raw byte-packed version word
        // (24-bit A.B.C, or 32-bit A.B.C.D when byte 3 != 0 — decoded app-side
        // in AMDSmuReadback.formatSmuVersion), [1] = 1 once the timer command
        // gate has read the command successfully this boot. Read-only: served
        // From the timer cache, never a live SMU read on a user thread.
        case 47: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 2;
            arguments->scalarOutput[0] = provider->smuFirmwareVersionRaw;
            arguments->scalarOutput[1] = provider->smuVersionPolled ? 1 : 0;

            break;
        }

        // Get active PBO scalar: [0] = raw 0x6C response word (IEEE-754
        // float 1.0–10.0, decoded app-side in AMDSmuReadback — different
        // encoding than the 0x58 write), [1] = 1 once the timer has read the
        // command successfully this boot. Read-only, rides the
        // boost-telemetry throttle cache.
        case 48: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 2;
            arguments->scalarOutput[0] = provider->smuActiveScalarRaw;
            arguments->scalarOutput[1] = (provider->smuActiveScalarRaw != 0) ? 1 : 0;

            break;
        }

        // Get OC capability report: [0] = 1 when the kext accepts OC-mode
        // and all-core frequency commands on this silicon (the family's
        // command set), [1] = cached ProcessorParameters
        // (0x6F) bitfield for app-side context (bit 0 IsOverclockable fuse),
        // [2] = OC-mode cache state (0 = never touched by this driver this
        // boot, 1 = enabled via 0x5A, 2 = disabled via 0x5B — the SMU has no
        // read-back, and 0 honestly means "unknown"). [3] = 1 when the kext
        // accepts frequency overrides (behind the OC-mode gate; per-CCD
        // needs selector 62 bit 5 too) — same verdict as [0]; the app mirrors the kext's
        // fixed 8-CCD cache model. 1.28.0 shipped [3] as reserved 0, so
        // pre-1.29 apps reading 0 simply hide those controls (compatibility-
        // safe promotion).
        // Read-only: no SMU traffic, cache only.
        case 49: {
            if(!provider)
                return kIOReturnNoDevice;

            // [4] = 1 while the OC heat throttle holds a lowered fixed
            // frequency, [5] = the package temperature when it started (°C),
            // [6] = the highest fixed MHz in force now (0 = not throttling).
            // Only filled for a caller that offers room for them, so a
            // four-scalar client (the shipping app) keeps working unchanged.
            uint32_t outRoom = arguments->scalarOutputCount;
            arguments->scalarOutput[0] = provider->smuOcSupported() ? 1 : 0;
            arguments->scalarOutput[1] = provider->smuProcessorParametersRaw;
            arguments->scalarOutput[2] = provider->smuOcModeState;
            arguments->scalarOutput[3] = provider->smuOcSupported() ? 1 : 0;
            arguments->scalarOutputCount = 4;
            if (outRoom >= 6) {
                arguments->scalarOutput[4] = provider->ocThermalThrottling ? 1 : 0;
                arguments->scalarOutput[5] = (uint64_t)(uint32_t)(provider->ocThermalStartC + 0.5f);
                arguments->scalarOutputCount = 6;
                if (outRoom >= 7) {
                    arguments->scalarOutput[6] = provider->ocThermalMHz;
                    arguments->scalarOutputCount = 7;
                }
            }

            break;
        }

        // Set OC mode (privileged): [0] = 1 enable (RSMU 0x5A) or 0 disable
        // (RSMU 0x5B), Arg0 0 in both cases (ZenStates-Core). [1] = 1 also
        // writes the PBO scalar back to 1.0 via 0x58 after a disable, since
        // some SMU firmware does not reset it. Frequency overrides are
        // selector 51, the VID selector 65. The provider enforces the
        // command-set gate.
        case 50: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(50))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 2)
                return kIOReturnBadArgument;

            uint32_t enable = (uint32_t)arguments->scalarInput[0];
            uint32_t resetScalar = (uint32_t)arguments->scalarInput[1];
            if (enable > 1 || resetScalar > 1)
                return kIOReturnBadArgument;

            if (!provider->smuOcSupported())
                return kIOReturnUnsupported;

            if (provider->controlLock) IOLockLock(provider->controlLock);
            int rc = provider->setOcMode(enable == 1, resetScalar == 1);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (rc < 0) {
                if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                if (rc == -4) return kIOReturnNotReady;
                if (rc == -10) return kIOReturnTimeout;
                if (rc == -13) return kIOReturnBusy;
                return kIOReturnError;
            }
            break;
        }

        // Set frequency override (privileged): [0] = mode (0 all-core
        // via 0x5C, 1 per-CCD via 0x5D), [1] = MHz for all-core mode,
        // [2..9] = per-CCD MHz (entry i targets CCD startCcd + i),
        // [10] = startCcd, [11] = CCD count for per-CCD mode (contiguous
        // window — the app applies one CCD with startCcd = ccd, count = 1).
        // All-core mode takes 2 scalars, per-CCD mode 12. Envelopes mirror
        // the kernel: 400..8000 MHz, startCcd + count <= 8. CCDs are counted
        // in order of the enabled ones; the kernel builds every core mask
        // itself, user space only sends MHz. OC mode must have been enabled
        // by this driver earlier this boot (kIOReturnNotPermitted otherwise).
        // Output scalars: [0] = 0 on success, [1] = programmed MHz (all-core
        // mode) or 0, [2] = 0x5C argument (all-core mode) or 0, [3] = CCD
        // count processed, [4..7] reserved 0.
        case 51: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(51))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 2 && arguments->scalarInputCount != 12)
                return kIOReturnBadArgument;

            uint32_t mode = (uint32_t)arguments->scalarInput[0];
            if (mode > 1)
                return kIOReturnBadArgument;

            if (!provider->smuOcSupported())
                return kIOReturnUnsupported;

            int rc;
            uint32_t maskUsed = 0;
            uint32_t ccdsDone = 0;

            // Both paths run under controlLock, like selector 50: the OC-mode
            // gate they check (smuOcModeState) is what selector 50 writes, and
            // the per-CCD sequence is meant to run as one hold.
            if (mode == 0) {
                if (arguments->scalarInputCount != 2)
                    return kIOReturnBadArgument;
                uint32_t mhz = (uint32_t)arguments->scalarInput[1];
                if (provider->controlLock) IOLockLock(provider->controlLock);
                rc = provider->setOverclockFreqAllCores(mhz);
                // the user's own choice replaces anything the heat throttle did
                if (rc == 0) provider->ocThermalEndOnUserFreqWrite();
                if (provider->controlLock) IOLockUnlock(provider->controlLock);
                maskUsed = mhz & 0xFFFFF;
            } else {
                if (arguments->scalarInputCount != 12)
                    return kIOReturnBadArgument;
                uint32_t startCcd = (uint32_t)arguments->scalarInput[10];
                uint32_t ccdCount = (uint32_t)arguments->scalarInput[11];
                if (ccdCount == 0 || startCcd >= AMDRyzenCPUPowerManagement::kOC_MAX_CCDS ||
                    startCcd + ccdCount > AMDRyzenCPUPowerManagement::kOC_MAX_CCDS)
                    return kIOReturnBadArgument;
                uint32_t mhzByCcd[AMDRyzenCPUPowerManagement::kOC_MAX_CCDS];
                for (uint8_t c = 0; c < ccdCount; c++) {
                    if (arguments->scalarInput[2 + c] > 8000)
                        return kIOReturnBadArgument;
                    mhzByCcd[c] = (uint32_t)arguments->scalarInput[2 + c];
                }
                if (provider->controlLock) IOLockLock(provider->controlLock);
                rc = provider->setOverclockFreqPerCcd(mhzByCcd, (uint8_t)ccdCount, (uint8_t)startCcd);
                // the user's own choice replaces anything the heat throttle did
                if (rc == 0) provider->ocThermalEndOnUserFreqWrite();
                if (provider->controlLock) IOLockUnlock(provider->controlLock);
                ccdsDone = (rc == 0) ? ccdCount : 0;
            }

            if (rc < 0) {
                if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                if (rc == -2) return kIOReturnBadArgument;
                if (rc == -3 || rc == -12) return kIOReturnNotPermitted;   // OC gate closed / SMU refused
                if (rc == -4) return kIOReturnNotReady;        // thermal
                if (rc == -10) return kIOReturnTimeout;
                if (rc == -13) return kIOReturnBusy;
                return kIOReturnError;
            }

            arguments->scalarOutputCount = 8;
            arguments->scalarOutput[0] = 0;
            arguments->scalarOutput[1] = (mode == 0) ? (uint32_t)arguments->scalarInput[1] : 0;
            arguments->scalarOutput[2] = maskUsed;
            arguments->scalarOutput[3] = ccdsDone;
            arguments->scalarOutput[4] = 0;
            arguments->scalarOutput[5] = 0;
            arguments->scalarOutput[6] = 0;
            arguments->scalarOutput[7] = 0;

            break;
        }

        // Get frequency-override cache (read-only): [0] = all-core
        // cache MHz (0 = never written by this driver this boot), [1] = CCD
        // count from the kext's start-time register probe (0 = probe not
        // ready or no AMD host — the app falls back to its own estimate),
        // [2..9] = per-CCD caches (array index = CCD index, 0 = never
        // Written). Cache only — no SMU traffic.
        case 52: {
            if(!provider)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 10;
            if (provider->controlLock) IOLockLock(provider->controlLock);
            arguments->scalarOutput[0] = provider->ocFreqMHzAllCores;
            arguments->scalarOutput[1] = provider->ccdCount;
            for (uint8_t c = 0; c < AMDRyzenCPUPowerManagement::kOC_MAX_CCDS; c++)
                arguments->scalarOutput[2 + c] = provider->ocFreqMHzPerCcd[c];
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            break;
        }

        // Mailbox health diagnostics (privileged): runs the provider's
        // three boot-diagnostic probes on demand — SMN aperture (Tctl word),
        // TestMessage round-trip (0x01: Res0 = Arg0 + 1 → 0x43) and GetSMUVersion (0x02)
        // — and returns the full raw report through structure output so the
        // app can surface a health report without log show. Privileged
        // because it adds SMU mailbox traffic on demand (same policy as
        // selector 57 op 2); serialized under rendezvousLock like the
        // capture path. Struct layout (little-endian, 4-byte fields, 48
        // bytes total; int fields carry SMUResponse/timeout codes):
        //   [0] mailboxSupported  [1] msgReg       [2] argReg      [3] rspReg
        //   [4] curveOptimizerCmd [5] smnTctlRaw   [6] testRsp     [7] testArg0
        //   [8] testElapsedUs     [9] versionRsp  [10] versionRaw [11] versionElapsedUs
        case 58: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(58))
                return kIOReturnNotPrivileged;

            AMDRyzenCPUPowerManagement::SMUDiagnosticReport report;
            if (provider->rendezvousLock) IOLockLock(provider->rendezvousLock);
            provider->runMailboxDiagnostics(report);
            if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);

            struct SMUDiagWire {
                uint32_t mailboxSupported;
                uint32_t msgReg;
                uint32_t argReg;
                uint32_t rspReg;
                uint32_t curveOptimizerCmd;
                uint32_t smnTctlRaw;
                int32_t  testRsp;
                uint32_t testArg0;
                uint32_t testElapsedUs;
                int32_t  versionRsp;
                uint32_t versionRaw;
                uint32_t versionElapsedUs;
            };
            static_assert(sizeof(SMUDiagWire) == 48, "SMU diagnostic wire layout must stay 48 bytes");
            SMUDiagWire wire{};
            wire.mailboxSupported  = report.mailboxSupported;
            wire.msgReg            = report.msgReg;
            wire.argReg            = report.argReg;
            wire.rspReg            = report.rspReg;
            wire.curveOptimizerCmd = report.curveOptimizerCmd;
            wire.smnTctlRaw        = report.smnTctlRaw;
            wire.testRsp           = (int32_t)report.testRsp;
            wire.testArg0          = report.testArg0;
            wire.testElapsedUs     = report.testElapsedUs;
            wire.versionRsp        = (int32_t)report.versionRsp;
            wire.versionRaw        = report.versionRaw;
            wire.versionElapsedUs  = report.versionElapsedUs;

            // Report only what fits the caller's buffer.
            if (arguments->structureOutput == nullptr || arguments->structureOutputSize < sizeof(SMUDiagWire))
                return kIOReturnBadArgument;
            memcpy(arguments->structureOutput, &wire, sizeof(SMUDiagWire));
            arguments->structureOutputSize = sizeof(SMUDiagWire);
            arguments->scalarOutputCount = 0;
            break;
        }

        // Get PM-table info (read-only): [0] = table version word
        // (0x08 response, BCD-style e.g. 0x380904 → 38.09.04), [1] = version
        // polled flag, [2] = documented size in bytes for that version
        // (0 = unknown version — fail closed), [3] = physical base low 32,
        // [4] = physical base high 32, [5] = snapshot valid flag, [6] =
        // snapshot age in ms (0 = never captured). Cache only — no SMU
        // Traffic; unsupported on pre-1.30 kexts.
        case 56: {
            if(!provider)
                return kIOReturnNoDevice;

            provider->pmTableLastDemandMs = getCurrentTimeNs() / 1000000;
            if (provider->rendezvousLock) IOLockLock(provider->rendezvousLock);
            arguments->scalarOutputCount = 8;
            arguments->scalarOutput[0] = provider->pmTableVersionRaw;
            arguments->scalarOutput[1] = provider->pmTableVersionPolled ? 1 : 0;
            arguments->scalarOutput[2] = provider->pmTableSize;
            arguments->scalarOutput[3] = (uint32_t)(provider->pmDramBase & 0xFFFFFFFF);
            arguments->scalarOutput[4] = (uint32_t)(provider->pmDramBase >> 32);
            arguments->scalarOutput[5] = provider->pmMapValid ? 1 : 0;
            {
                uint64_t nowMs = 0;
                if (provider->pmTableCapturedMs != 0) {
                    nowMs = getCurrentTimeNs() / 1000000;
                }
                arguments->scalarOutput[6] = (provider->pmTableCapturedMs != 0 && nowMs > provider->pmTableCapturedMs)
                    ? (uint64_t)(nowMs - provider->pmTableCapturedMs) : 0;
            }
            arguments->scalarOutput[7] = 0;
            if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);

            break;
        }

        // PM-table raw access: op 1 = read a chunk of the snapshot
        // (structure output; [0] = byte offset, clamped so offset+count stay
        // inside the captured table — never reads past pmTableSize, never
        // touches the SMU); op 2 = force an immediate capture cycle (0x08
        // once, then 0x05 → 0x06 → map → copy), privileged because it adds
        // SMU mailbox traffic on demand.
        case 57: {
            if(!provider)
                return kIOReturnNoDevice;

            uint32_t op = (arguments->scalarInputCount >= 1)
                ? (uint32_t)arguments->scalarInput[0] : 1;

            if (op == 2) {
                if(!hasPrivilege(57))
                    return kIOReturnNotPrivileged;

                if (provider->rendezvousLock) IOLockLock(provider->rendezvousLock);
                int rc = provider->forcePMTableCapture();
                if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);

                IOLog("AMDRyzenCPUPMUserClient: selector 57 op 2 (forcePMTableCapture) pid=%d rc=%d\n",
                      proc_selfpid(), rc);

                if (rc < 0) {
                    if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                    if (rc == -14) return kIOReturnUnsupported;   // unknown table version
                    if (rc == -15) return kIOReturnIOError;
                    if (rc == -10) return kIOReturnTimeout;
                    if (rc == -13) return kIOReturnBusy;
                    return kIOReturnError;
                }
                arguments->scalarOutputCount = 1;
                arguments->scalarOutput[0] = 0;
                break;
            }

            if (op != 1)
                return kIOReturnBadArgument;

            // op 1: chunked snapshot read. Serialize against the timer's
            // capture path so callers never observe a partially-copied buffer.
            provider->pmTableLastDemandMs = getCurrentTimeNs() / 1000000;
            arguments->scalarOutputCount = 0;
            if (provider->rendezvousLock) IOLockLock(provider->rendezvousLock);

            uint32_t offset = (arguments->scalarInputCount == 2)
                ? (uint32_t)arguments->scalarInput[1] : 0;
            uint32_t tableSize = provider->pmTableSize;
            if (!provider->pmMapValid || tableSize == 0) {
                if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);
                return kIOReturnNotReady;
            }
            if (offset >= tableSize) {
                if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);
                return kIOReturnBadArgument;
            }

            uint32_t available = tableSize - offset;
            uint32_t maxLen = arguments->structureOutputSize;
            // Partial reads are allowed here: copy what fits and report it.
            if (maxLen == 0 || arguments->structureOutput == nullptr) {
                if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);
                return kIOReturnBadArgument;
            }
            uint32_t copyCount = (maxLen < available) ? maxLen : available;
            arguments->structureOutputSize = copyCount;
            memcpy(arguments->structureOutput, provider->pmTableSnapshot + offset, copyCount);

            if (provider->rendezvousLock) IOLockUnlock(provider->rendezvousLock);
            break;
        }

        // Set PBO limits: PPT mW, TDC mA, EDC mA. Privilege required.
        case 41: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(41))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 3)
                return kIOReturnBadArgument;

            uint32_t ppt = (uint32_t)arguments->scalarInput[0];
            uint32_t tdc = (uint32_t)arguments->scalarInput[1];
            uint32_t edc = (uint32_t)arguments->scalarInput[2];

            // Hard safety envelope: reject limits outside 1000..500000
            // milli-units (1..500 W for PPT, 1..500 A for TDC/EDC) — nothing
            // the silicon could have shipped with falls outside this band.
            if (ppt < 1000 || ppt > 500000 || tdc < 1000 || tdc > 500000 || edc < 1000 || edc > 500000)
                return kIOReturnBadArgument;

            if (!provider->smuPptLimitsSupported() && !provider->smuApuLimitsSupported())
                return kIOReturnUnsupported;

            // Serialize the writes; abort on first failure so the UI never
            // shows a half-applied set as success.
            if (provider->controlLock) IOLockLock(provider->controlLock);
            int rc = provider->setPowerLimits(ppt, tdc, edc);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (rc < 0) {
                if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                if (rc == -4) return kIOReturnNotReady;
                if (rc == -10) return kIOReturnTimeout;
                if (rc == -13) return kIOReturnBusy;
                return kIOReturnError;
            }
            break;
        }

        // Set PBO scalar: %x100 (100..1000). Privilege required.
        case 42: {
            if(!provider)
                return kIOReturnNoDevice;

            if(!hasPrivilege(42))
                return kIOReturnNotPrivileged;

            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;

            uint32_t scalar = (uint32_t)arguments->scalarInput[0];
            if (scalar < 100 || scalar > 1000)
                return kIOReturnBadArgument;

            if (!provider->smuScalarSupported())
                return kIOReturnUnsupported;

            if (provider->controlLock) IOLockLock(provider->controlLock);
            int rc = provider->setPboScalar(scalar);
            if (provider->controlLock) IOLockUnlock(provider->controlLock);

            if (rc < 0) {
                if (rc == -1 || rc == -11) return kIOReturnUnsupported;
                if (rc == -4) return kIOReturnNotReady;
                if (rc == -10) return kIOReturnTimeout;
                if (rc == -13) return kIOReturnBusy;
                return kIOReturnError;
            }
            break;
        }

        // Temperatures of the memory modules, read only, no privilege, only
        // with the boot argument -amddimm. 16 bytes for each module that has
        // a sensor: slot (uint32, 0-7, SPD address 0x50 + slot), kind
        // (uint32, 4 or 5 for DDR4 or DDR5), thousandths of a degree Celsius
        // (int32, 0 = no reading) and age in ms (uint32, 0xFFFFFFFF never
        // read). Scalar 0: 1 reading, 2 another driver works on the memory
        // bus, 3 no module has a sensor, 4 the bus does not answer.
        // kIOReturnNoDevice without the boot argument. The answer never waits
        // for the bus: the first call only starts it, and it stops 10 s after
        // the last. Ask once in 2 s. (112-115 had another meaning in a test
        // version of this driver and stay free.)
        case 116: {
            AMDRyzenCPUPowerManagement::DimmReading readings[DimmSensors::kSLOTS];
            uint32_t count = 0;
            const uint32_t state = provider->copyDimms(readings, count);
            if (state == AMDRyzenCPUPowerManagement::kDIMM_NONE)
                return kIOReturnNoDevice;
            if (!arguments->structureOutput || arguments->structureOutputSize < sizeof(readings))
                return kIOReturnBadArgument;
            arguments->scalarOutputCount = 1;
            arguments->scalarOutput[0] = state;
            arguments->structureOutputSize = count * (uint32_t)sizeof(readings[0]);
            memcpy(arguments->structureOutput, readings, count * sizeof(readings[0]));
            break;
        }

        default: {
            IOLog("AMDRyzenCPUPMUserClient::externalMethod: invalid selector %u\n", selector);
            return kIOReturnUnsupported;
        }
    }

    return kIOReturnSuccess;
}
