# AMDRyzenCPUPowerManagement & SMCAMDProcessor

The two kernel extensions behind RyzenStatus's AMD features, for AMD Zen processors (Zen 1 through Zen 5) on macOS 13 Ventura through macOS 26 Tahoe. Current version: **3.52.1**.

- **`AMDRyzenCPUPowerManagement.kext`** is the core driver: it reads the CPU's sensors, owns the idle loop, talks to the SMU, writes energy preference through CPPC, drives the Super I/O fan controllers and serves all of it to user space through an IOKit UserClient.
- **`SMCAMDProcessor.kext`** is a VirtualSMC plugin that publishes those readings as SMC keys, so any app that reads the SMC (iStat Menus, TG Pro, HWMonitor) sees CPU temperature, power, clocks and fans.

The RyzenStatus app is the user interface for both; this folder holds their source.

A third, optional kext lives here too: **`AMDCCDScheduler.kext`** (0.4.0, in `AMDCCDScheduler/`). It is a small Lilu plugin for CPUs with two or more CCDs: stock macOS keeps scattering each app's threads across both CCDs, and the kext gives each app a home CCD where its threads start while that CCD has a free physical core, so threads that talk to each other share one L3 cache (a Node worker pool ran about 12% faster on a 5900XT; an all-core zstd job did not change). 0.4.0 adds two rules that are off by default: `debug.ccd_rank` starts threads on the best cores by the ranking this driver hands over, and `debug.ccd_rest` lets an app leave a busy CCD after a rest. It hooks one scheduler function only after checking its bytes, and those of the CPU picker it reads from, against the macOS kernels it was written for (14.8.9, 15.8.2/15.8.3, 26.7.2 to 26.7.4), and stays off elsewhere. Its hook logic has user-space tests in `AMDCCDScheduler/tests`. See [docs/CCD_SCHEDULER.md](../docs/CCD_SCHEDULER.md).

---

## What the driver does

### Power management (3.42.0)
- **SMU per family.** Each family has its own SMU command set and mailbox registers: Zen and Zen+, Zen 2, Zen 3, Threadripper 5000 (Chagall), AM5 and Threadripper 7000, and the Raven Ridge/Picasso, Renoir/Cezanne and Rembrandt/Phoenix APUs. Power limits (PPT/TDC/EDC, or STAPM/fast/slow on APUs), the cHTC temperature limit, the PBO scalar, OC mode with all-core and per-CCD frequency and voltage, Curve Optimizer (per core and all-core), a boost ceiling and the PM table go through the commands of the running family. A family without a command reports it unsupported instead of receiving another chip's command. On Zen 5 (family 1Ah) that means model 44h only, Granite Ridge: it is the only desktop model `ryzen_smu` lists for that family (24h, 60h and 70h are laptop parts), so the models around it get no SMU command until one is confirmed. The driver publishes what the CPU accepts as a capability report, and the app builds its controls from it.
- **Energy preference (EPP) through MSRs or ACPI.** Where the CPPC MSRs exist (probed, not trusted from CPUID), EPP is written there. Where the firmware publishes CPPC only through ACPI, as on Ryzen 5000 desktop parts, the driver reads each processor's `_CPC`, finds the PCC channel in the PCCT (or the system memory registers) and writes EPP, the request range and autonomous selection through it, the way Linux `amd-pstate` does in shared memory mode. A diagnostic report and a firmware read-back show what it found. The request range can be narrowed with a minimum and a maximum performance level (selectors 68/69, like `scaling_min_freq`/`scaling_max_freq`); each core clamps them to its own range, and they hold only in autonomous mode. When an ACPI request to switch it on gets no answer in time, the app hears an error, but the firmware may still take it. The driver looks at the registers once the channel is free and then says on if it is on (3.50.0).
- **Deep idle (CC6).** The driver owns the idle loop on every family and sends idle cores to CC6 through the firmware's C-state I/O address (read from MSR `0xC0010073`, never overwritten). It is switched live from the app; `amdcstate=1` forbids it and `-amdnoidle` leaves idle to macOS.
- **Waking threads stay on their core (3.47.0).** macOS asks the driver which core a waking thread should use when the thread's last core is idle, and the answer is that core, where its caches still are. Until 3.46 a sleeping core was passed over for the one that had left idle last, which was usually busy: normal threads then went to the first idle core and real-time threads pushed somebody out. `sysctl debug.amd_wake_core` switches between both without a restart (0 new, 1 old) and `Tools/wake-core/compare.zsh` measures them against each other.
- **Best cores on every Ryzen (3.47.0).** The firmware ranks the cores by how fast each one can go. The driver now reads that ranking from ACPI CPPC too, once at boot and with CPPC off, so Ryzen 5000 desktop parts mark their best cores in RyzenStatus. Before, the list was all zeros there. Since 3.48.0 the driver also leaves the ranking where other kexts find it, as `AMDRyzenCoreRanking` in `IOResources`; the driver itself steers nothing to those cores, `AMDCCDScheduler` 0.4.0 can.
- **Core Performance Boost and P-states.** Boost on and off for every family; the legacy P-state controls only where the family allows them (Zen 1 and Zen 2).
- **No temperature gate on SMU writes.** A power limit, a Curve Optimizer offset or a frequency override is sent when the app asks for it, hot or not: the CPU keeps its own limits (Tjmax, the cHTC limit and the CPPC throttle), and power limits are what cuts the heat. A mailbox that does not answer is never overwritten mid-command.

### Telemetry
- Package and per-core power (RAPL, MSR `0xC001029A` per core), per-core effective clocks and C0 share, package and per-CCD temperatures, SVI2 voltages where available, and the SMU PM table (socket power, peak temperature, fabric and memory clocks, per-core CC6 residency) on the table versions with a known layout.
- Motherboard temperature from the Super I/O chip, for any app that reads SMC keys (`Tm0P`, and `Te0D` in RyzenStatus), and every temperature input of the chip by name through selector 107. Values that make no sense are left out (3.47.0).
- AIO pump speed, CPU current, VRM, chipset and `T_Sensor` temperatures and the water header of the ROG Crosshair VII Hero, which only the board's embedded controller has, through selector 108. Read the way the BIOS reads them, under the ACPI global lock, and only while an app asks. No other board is touched (3.48.0). See [docs/SUPERIO.md](../docs/SUPERIO.md).
- Why the machine last restarted, as the processor's own FCH noted it (`S5_RESET_STATUS`: reset button, power button held, software restart, overheating, watchdog, uncorrected error and a few more), through selector 109. It is read once when the driver starts, on family 17h and later and never in a virtual machine, and never written, so a bit can be left from an earlier restart (3.49.0).
- Interrupt-context work never touches the FPU; a checker (`Tools/check-kext-fpu.py`) verifies the built binary.

### Fans
- Native RPM read-back and PWM control for Nuvoton NCT668X/NCT67XX (NCT6106D, NCT6116D, NCT6122D/NCT6126D, NCT6775F, NCT6776D/F, NCT6779D, NCT6791D–NCT6799D, NCT6701D) and ITE IT86XXE (IT8665E, IT8686E, IT8688E, IT8689E) Super I/O chips.
- Fan curves evaluated inside the driver every 500 ms from a 256-point table, with smoothing, hysteresis, ramp limits and an emergency guard at 85 °C, so the fans keep following temperature with the app closed. With more than one AMD GPU, the curve's GPU temperature comes from the card driving the display (or the one with the fan sensors), never from a Navi 24, an unsupported card, or a Navi 22 that drives no display. Neither Apple's driver nor NootRX takes a Navi 24 (RX 6400, 6500 XT), so it can't be the card in use, and the kext doesn't read it.
- BIOS fan curves on ASUS boards with an IT8665E: the curves read a temperature input that firmware only writes at boot and on wake, so under macOS they followed the temperature of that moment. The driver writes the CPU temperature into that input (measured on a ROG Crosshair VII Hero), so fans left to the BIOS follow the CPU, after sleep too.

---

## Supported AMD processors

| Generation | Family / models | CPUs | SMU command set | Legacy P-states |
|---|---|---|---|---|
| Zen, Zen+ | 17h 01h, 08h | Ryzen 1000/2000, Threadripper 1000/2000 | Summit Ridge / Pinnacle Ridge | ✅ |
| Zen, Zen+ APU | 17h 11h, 12h, 18h, 20h | Raven Ridge, Picasso, Dali | Raven (STAPM/fast/slow) | ✅ |
| Zen 2 | 17h 31h, 71h | Ryzen 3000, Threadripper 3000 | Matisse | ✅ |
| Zen 2 APU | 17h 60h, 68h | Renoir, Lucienne | Renoir/Cezanne (STAPM/fast/slow) | ✅ |
| Zen 3 | 19h 21h–2Fh | Ryzen 5000 desktop | Vermeer | — |
| Zen 3 HEDT | 19h 08h | Threadripper 5000 | Chagall | — |
| Zen 3 APU | 19h 50h | Cezanne, Barcelo | Renoir/Cezanne (STAPM/fast/slow) | — |
| Zen 3+, Zen 4 APU | 19h 3Fh, 40h, 44h, 74h, 75h, 78h, 7Ch | Rembrandt, Phoenix, Hawk Point | Rembrandt/Phoenix (STAPM/fast/slow) | — |
| Zen 4 | 19h 61h; 18h | Ryzen 7000; Threadripper 7000 | AM5 | — |
| Zen 5 | 1Ah 44h | Ryzen 9000 | AM5 | — |

Telemetry, fans, boost and deep idle work on every family the AMD Vanilla patches boot. Energy preference uses the CPPC MSRs where the CPU has them and ACPI CPPC where the firmware publishes it (Ryzen 5000 desktop parts use ACPI); the path each CPU really uses is shown in RyzenStatus under **Settings › AMD Ryzen › Hardware Validation**. Per-core Curve Optimizer needs a verified fuse core map and is offered on Ryzen 5000 desktop parts; elsewhere the all-core margin is used where the family has it.

---

## Installation & OpenCore setup

### Kext loading order
1. `Lilu.kext`
2. `VirtualSMC.kext`
3. `AMDRyzenCPUPowerManagement.kext` (core driver, required)
4. `SMCAMDProcessor.kext` (VirtualSMC sensor plugin)
5. `AMDCCDScheduler.kext` (optional, experimental, multi-CCD CPUs; only needs Lilu)

The prebuilt pair ships inside every RyzenStatus release, in the disk image and as `AMDRyzenCPUPowerManagement-Kexts.zip`. Install both from the same release as the app. `AMDCCDScheduler.kext` ships in the same disk image (and as `AMDCCDScheduler-Kext.zip`); boot it the first time with a fallback EFI at hand. Its boot arguments: `-ccdoff` (do not load), `ccdmode=0` (start switched off), `ccdmode=2` (the 0.1.0 behaviour, for comparisons), `ccdrank=0` (do not use the core ranking), `ccdrest=0` (never let go of a CCD), `-ccddbg` (debug log).

### OpenCore requirements
- OpenCore 0.7.1 or newer with the AMD Vanilla kernel patches.
- `ProvideCurrentCpuInfo` enabled.

### Boot arguments
- **`-amdpnopchk`**: lets RyzenStatus write (fans, EPP, presets, Curve Optimizer) without running as root. Any local process can then issue privileged writes through the UserClient, so use it only on a trusted personal machine. Without it, telemetry still works and writes need root.
- **`-amdcppcactive`**: starts CPPC autonomous mode at boot, before the app runs; the app then sends the EPP it wants.
- **`amdcstate=1`**: forbids deep idle (CC6).
- **`-amdnoidle`**: leaves the idle loop to macOS (`hlt` only), for troubleshooting.
- **`amdwakecore=1`**: starts with the wake choice used until 3.46 (`debug.amd_wake_core`).
- **`-amdnoec`**: leaves the embedded controller of ASUS boards alone.
- **`-amddimm`**: reads the temperature of memory modules that have a sensor, over the chipset's memory bus, while RyzenStatus shows it. Only reads. Off by default because it has not been tried on hardware yet. It stays off next to Candela ram and macUSPCIO; do not use it with another program that controls memory lights.
- **`-amdsioenable`**: after a sleep, switches back on the parts of a Nuvoton chip, NCT6791 or later, that the BIOS left off (register `0x30`). Not tried on hardware yet. Without it the driver only logs the difference.
- **`amdpp1ratio=<percent>`**: on Zen 1 and Zen 2, sets the P1 state as a percentage of P0 (80 by default).
- **`-amdpdbg`**: verbose driver logging, for troubleshooting.

### Privilege model
Any process may open the UserClient to **read** telemetry. **Writes** require root or `-amdpnopchk`. Authorization never depends on the process name.

---

## Helping with new CPUs

Register maps, SMU commands and temperature offsets change between families and cannot be guessed. If your CPU is missing from the table, or a control says it is unsupported on a chip that should have it, open an issue in the [RyzenStatus repository](https://github.com/DrogaBox/ryzenstatus-utils/issues) with:

- the CPU model and, from **Hardware Validation**, the capability list, the EPP path and the ACPI CPPC report;
- the driver log from the last boot: `sudo dmesg | grep AMDRyzen`;
- your motherboard and Super I/O chip, for fan support.

Writing to the wrong SMU or SMN address can leave the SMU in a bad state until a CMOS clear, so a control stays off on a family until its commands are known.

---

## Credits & Community Acknowledgements

### Original Authors & Contributors
- **trulyspinach** for the original framework and kext base.
- **aluveitie** for improvements and macOS Sequoia/Tahoe adaptations.
- **mauricelos**, **Lorys89**, **mbarbierato** for SMC SuperIO chip drivers.

### AMD-OSX Community Recognition
Special recognition to the AMD-OSX community for research, development, and testing:
- **Shaneee**: Core developer and administrator of AMD-OSX.
- **AlGrey**: Developer of the core AMD Vanilla kernel patches.
- **Edhawk**, **CorpGhost**, **Royal**: Forum moderators, ACPI experts, and community support leaders.
- **AMD-OSX Discord Community Testers**: Special thanks to fabiosun, Kackvogel 4K, Can, and MacOSx11 for extensive hardware testing across Zen 4 and Zen 5 silicon.

---

## Why This Matters

### For AMD CPU users on macOS

AMD never had native Apple support. While Intel and Apple Silicon users have power management, temperature sensors, and fan control built into the operating system, AMD users rely entirely on kexts like this one for their system to function properly. Without this driver:

- **No CPU telemetry**: You cannot read temperature, frequency, voltage, or power draw from your processor.
- **No fan control**: Fans either run at 100% constantly or fail to respond to actual temperature.
- **No efficient power management**: The CPU stays at high frequencies at all times, increasing power draw and heat.
- **No VirtualSMC sensors**: Apps like iStat Menus, TG Pro, or HWMonitor cannot read any motherboard sensors.

This software **replaces the entire monitoring and control layer** that Apple should have provided for AMD. Without it, a Ryzentosh is a blind, loud, and inefficient system.

## Safety Disclaimer & Liability

> [!CAUTION]
> **WARNING & DISCLAIMER OF LIABILITY:**
> This software interacts directly with low-level CPU hardware registers, Model-Specific Registers (MSRs), and the System Management Unit (SMU) to control CPU voltages, frequencies, and power limits. Incorrect settings can cause system instability, data loss, kernel panics, or permanent hardware damage.
>
> By using this software, you agree that **absolute responsibility rests entirely with the user**. The authors and contributors assume no liability whatsoever for any damage, loss, or side effects to your hardware, software, or personal property—regardless of whether it results in a crashed computer, data corruption, the end of the world, or an alien invasion. Use at your own risk.
