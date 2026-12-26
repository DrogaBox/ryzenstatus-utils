# The Super I/O fan layer

This document explains the part of `AMDRyzenCPUPowerManagement.kext` that reads
and controls physical fans and reads the board's voltages, why it is easy to get
wrong, and what is actually verified on hardware versus assumed. Read it before changing anything under
`SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement/SuperIO/`.

The short version: this code drives real fans through an open-loop path with no
RPM feedback in the control decision. A mistake here does not raise an exception
or turn a test red. It shows up as hot silicon, or as a stalled pump.

## What the layer is

A Super I/O chip is a small controller on the motherboard that owns the fan
headers, the tachometers, and a set of temperature and voltage sensors. It is
reached through legacy LPC I/O ports, not PCI. Two families are supported:

| Family | Driver | Parts |
|---|---|---|
| Nuvoton | `ISSuperIONCT668X`, `ISSuperIONCT67XXFamily` | NCT6106D, NCT6116D, NCT6122D/NCT6126D, NCT6775F, NCT6776D/F, NCT6779D … NCT6799D, NCT6701D, NCT668X |
| ITE | `ISSuperIOIT86XXEFamily` | IT8688E, IT8686E, IT8665E, IT8689E |

`ISSuperIOSMCFamily` is the base class. Anything added there needs an inline
default so a family that does not implement it keeps working unchanged — see
`getFanRPMValid()` for the pattern.

## How a chip is identified

`ISSuperIOIT86XXEFamily::getDevice()` probes ports `0x2E` and `0x4E`, reads the
device-ID bytes, and matches them against the four IDs above. The composed value
is handed to the constructor as `chipIntel`, so **the running chip is known at
runtime**. Any behaviour that differs per chip must branch on that value rather
than on an assumption about which board this is.

The chip is logged at load:

```
probe IT86XXE
IT8665E chip identified
SMC Chip id:86 revision:65
```

On macOS that goes to the unified log, not to `dmesg` — `dmesg` is a Linux habit
and returns nothing useful here:

```sh
log show --last boot --predicate 'eventMessage CONTAINS "chip identified"'
```

The kext does not publish the chip in the IORegistry, so `ioreg` will not tell
you either. If you need it without the log, infer it from behaviour: see the
register-map section below.

## Two register maps, not one

This is the trap that cost the most time. The ITE parts do **not** share one
register layout. Linux's `it87` driver — the community's de-facto datasheet for
these chips — carries two tables and selects per chip in `it87_init_regs()`:

```c
static const u8 IT87_REG_FAN[]        = { 0x0d, 0x0e, 0x0f, 0x80, 0x82, 0x4c };
static const u8 IT87_REG_FANX[]       = { 0x18, 0x19, 0x1a, 0x81, 0x83, 0x4d };
static const u8 IT87_REG_PWM[]        = { 0x15, 0x16, 0x17, 0x7f, 0xa7, 0xaf };

static const u8 IT87_REG_FAN_8665[]   = { 0x0d, 0x0e, 0x0f, 0x80, 0x82, 0x93 };
static const u8 IT87_REG_FANX_8665[]  = { 0x18, 0x19, 0x1a, 0x81, 0x83, 0x94 };
static const u8 IT87_REG_PWM_8665[]   = { 0x15, 0x16, 0x17, 0x1e, 0x1f, 0x92 };
```

`it8686 / it8688 / it8689 / it8628` take the first set. `it8665 / it8655 / it8625`
take the second. Only two things differ, and both matter:

| Channel | Tachometer | PWM control mode |
|---|---|---|
| 0–2 | same in both | same in both |
| 3 | same in both | `0x7f` vs **`0x1e`** |
| 4 | same in both | `0xa7` vs **`0x1f`** |
| 5 | `0x4c/0x4d` vs **`0x93/0x94`** | `0xaf` vs **`0x92`** |

The **duty** register table is chip-independent — Linux keeps one
`IT87_REG_PWM_DUTY` for the whole family — which is why a duty reading can be
correct on a chip whose tachometer reading is not.

Until kext 3.34.17 this driver had only the first table and applied it to all
four parts. On an IT8665E that produced two distinct faults:

1. The sixth tachometer read `0x4c/0x4d`, which hold something else on that
   chip, so a healthy fan or pump reported a nonsense RPM.
2. Worse, `overrideFanControl()` and `setDefaultFanControl()` **wrote** the
   control-mode byte of channels 3–5 into `0x7f/0xa7/0xaf` instead of
   `0x1e/0x1f/0x92` — arbitrary writes into EC registers whose function on that
   chip is unknown.

The fix keeps both tables and resolves three pointers in the constructor from
`chipIntel`. A chip that is not an IT8665E keeps its exact previous behaviour.

### Diagnosing a wrong register map from behaviour

You do not need the chip ID to spot this. Compare the six channels against each
other:

- If exactly the **sixth** tachometer is implausible while the other five are
  sane, and duty reads sensibly on all six, you are on an IT8665E-class chip
  being read with the IT8688E table. Channel 5 is the only tachometer register
  that differs between the tables, so the fault localises to it.
- Convert the reported RPM back to a counter with `counter = 1.35e6 / (2 × RPM)`
  and compare its high byte against the other channels'. A healthy fan at
  800–1700 RPM has a high byte of `0x01`–`0x03`. A high byte an order of
  magnitude away means the byte is not a tachometer extension at all.

Worked example from the 5900XT reference machine, where the pump reported
40 RPM: counter ≈ 16875 = `0x41EB`, so the high byte read `0x41` against
`0x01`–`0x03` on its neighbours. Using the low byte alone gives
`1.35e6 / (2 × 0xEB)` ≈ **2872 RPM**, a credible pump speed.

## Fan headers are not all fans

The driver reports six channels with hardcoded generic names
(`kFAN_READABLE_STRS`: `CPU Fan`, `System 1 Fan`, `System 2 Fan`, `PCH Fan`,
`CPU OPT Fan`, `System 3 Fan`). Those names are **not** read from the board.
A real motherboard maps its own headers onto those channels however it likes, and
on an ASUS ROG Crosshair VII Hero one of them is `AIO_PUMP`.

This matters because the app can map a fan curve onto any channel:

- A **pump** should run at or near 100 % duty. Throttling it reduces coolant
  flow, which raises CPU temperature under load — the opposite of what a fan
  curve is for.
- `kCURVE_MIN_ACTIVE_PWM = 40` (≈15.7 %) is a sensible floor for a fan and far
  too low for a pump.
- The emergency guard only raises duty at ≥85 °C, which is after the damage a
  slow pump would already be doing.

The Super I/O cannot tell a pump from a fan; both are PWM outputs with a
tachometer. So this cannot be fixed in the driver — it has to be known by
whoever configures the curve. **Identify which channel is your pump and leave it
under BIOS control.**

A misread tachometer makes this worse in a second way: a pump reporting 40 RPM
looks permanently stalled to every RPM-based heuristic — the rotor-start floor in
selector 95, and any frozen-fan detector — so a healthy pump trips all of them at
once.

### Fan control mode bits

On the NCT67XX family the fan control-mode register carries the mode in bits
7:4, and bits 3:0 belong to the chip. Linux `reg_to_pwm_enable()` reads
`(reg >> 4) & 7` (bit 7 is not part of the mode) and `store_pwm_enable()`
writes `(reg & 0x0F) | (mode << 4)`. This driver reads BIOS auto control as
`((mode >> 4) & 7) != 0`, and when it takes a fan to manual it keeps the low
nibble of the mode register instead of writing a bare 0.

### Taking a fan and giving it back (kext 3.47.0)

`overrideFanControl()` reads what the firmware has in a fan's registers the
moment it takes the fan, and `setDefaultFanControl()` puts all of it back: the
control mode, the duty and, on ITE channels 1 to 3, the bit of register `0x13`.
Until 3.46 the Nuvoton driver gave back only the mode. On a header that the BIOS
leaves in manual mode that kept our last duty with nobody watching it, for
example 20 % after the app quit. LibreHardwareMonitor restores the same
registers in the same order.

A fan goes back when the user sets it to Auto, when the client that set it exits
or dies (selector 95 to 102 leave an owner behind), when a curve asks for 0,
before a sleep, before a shutdown or a restart, and before the chip is probed
again. After a wake a curve takes its fans with its first tick, and a manual duty
is written again by the kext if its client is still there. A fan nobody took is
never written.

`SuperIO/tests/run.sh` runs the real drivers against a model of the chip
(`fake_chip.hpp`) for every chip id: every register must be as it was found, the
bank register included, and a sensor pass must not write any.

### Channels the board does not wire

A chip can have more fan channels than the board connects: firmware gives the
pins of unused channels to other functions, and their RPM registers then read 0
forever. The probe reads the pin configuration for every NCT67XX chip, as Linux
`nct6775_check_fan_inputs()` does, and builds Linux's `has_fan` (tachometer
inputs) and `has_pwm` (PWM outputs). The id is taken with Linux's `0xFFF8`
mask, so every stepping of a listed part uses the same class and pin branch.
The chip-specific pin tables, fan/PWM register tables and voltage tables live
in `ISSuperIONCT67XXModel.hpp`; its host-side test is
`SuperIO/tests/run.sh`.

- **NCT6106D/NCT6116D/NCT6126D:** CR24 on NCT6106; CR1A, CR1B, CR24, CR2A,
  CR2B and CR2F on NCT6116/NCT6126.
- **NCT6775F:** CR2A and CR2C.
- **NCT6776D/F:** CR1C, CR24, CR27 and the logical-device enable at `0x30`.
- **NCT6779D and later:** global CR1A, CR1B, CR1C, CR1D, CR2A, CR2B, CR2D,
  CR2F, `CRE6` of the hardware monitor (LDN `0x0B`), and `CRE0`, `CREB` and
  `CRED` of LDN `0x12`. This includes the channel 7 checks on NCT6796/6797/6798
  and NCT6799 (`CR1A`/`CR1D` on 6797, `CR1B`/`CR1D`/`CR2B`/`CREB` on 6798,
  and the `VSB_CTL`/`AS_SEQ1` qualifiers plus `CRE6` on 6799).

Note the 6799 quirk: `CR1C` bits 6 and 7 enable the tachometers of channels 3
and 4 when **set**, the opposite of the older parts, while the PWM bits of
`CR1C` keep the old polarity.

A channel with neither pin wired reports `isFanPresent() == false`, and
selector 94 sets bit 2 for it. The app leaves such a channel out of its list but
keeps every other fan's index, so curve mappings, names and hidden flags stay on
the same header, and a saved mapping for a left-out channel is kept, not erased.
A channel with only its PWM pin wired stays listed: a fan run without a
tachometer must stay controllable. If a channel marked not wired ever reads
100 rpm or more, the driver lists it again and logs it: a misread configuration
can never hide a real fan.

The probe logs the registers and the masks with the chip's Linux name:

```sh
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "fan channels"'
```

What this does **not** do: a header that exists on the board but has nothing
plugged in is wired, so it stays listed at 0 rpm. Nothing in the chip tells an
empty header from a stopped fan.

### 0 rpm on a wired channel

0 is a trusted reading. On the NCT6798D/6799D the registers at
`0x4C0`..`0x4CE` hold RPM directly (Linux `fan_from_reg_rpm`, VirtualSMC reads
the same table); a stopped rotor reads 0 there. LibreHardwareMonitor reads the
13-bit counts at `0x4B0`..`0x4BA` and `0x4CC` instead (`rpm = 1350000 / count`),
and a stopped or absent fan saturates that count at `0x1FFF`, which it also
reports as 0 rpm. So falling back to the count when the RPM register reads 0
would gain nothing for a stopped fan, and would break zero-RPM fan modes if the
count ever held a stale value. The probe logs both registers per channel on an
NCT6799D, so a board where they disagree would show it.

## Why duty and RPM come from different places

Under BIOS SmartFan / SmartGuardian control the chip runs the fan itself and, on
many firmware versions, does not update the register that holds the commanded
duty. It reads 0 even though the fan is spinning. So:

- **RPM** always comes from the tachometer registers, via `updateFanRPMS()`.
- **Duty** comes from the duty register, via `updateFanControl()` — and when that
  register reads 0 while the tachometer says the fan is spinning, the driver
  falls back to estimating duty as `RPM / peakRPM × 255`.

On the NCT67xx family, while the BIOS runs a fan its duty is read from the
register the chip itself puts out (`REG_PWM_READ` in Linux's `nct6775`), and
the commanded one only while the driver holds the fan. The estimate remains for
a live register that reads 0. On the NCT6791 and later, channels 5 and 6
(counted from 0) have one register for both, there and here.

The estimate is a display convenience, not a control input. Two consequences
worth knowing:

- `fanPeakRPMs` is *learned* from observation, so the estimate is only meaningful
  once the fan has been seen near its maximum — typically the boot ramp. Early
  after boot the estimate reads high.
- You can tell an estimate from a real register read by watching them together:
  a real duty stays fixed while RPM jitters by a few counts; an estimate moves
  with RPM.

## The selector 93 / 94 cadence

Super I/O access is slow port I/O, so the user client rate-limits it: selectors
93 and 94 each act only on every fourth call. `getFans()` calls 93 and then 94
in one pass.

Those two counters must be **separate**, and it is not a style preference.
`OSIncrementAtomic` returns the pre-increment value. With one shared counter,
each `getFans()` consumes exactly two values, so the parity each selector sees
never changes: starting from 0, selector 93 always reads an even value and
selector 94 always reads an odd one. The gate is `% 4 == 0`, which only an even
value can satisfy — so **selector 94's branch was unreachable from boot** and
`updateFanControl()` was never called at all. Every fan reported `pwm 0` because
`fanThrottles` was never written after initialisation.

```
getFans   sel 93 sees   fires   sel 94 sees   fires
   1           0        yes          1         no
   2           2         no          3         no
   3           4        yes          5         no
   4           6         no          7         no
```

Fixed in 3.34.16 with a dedicated `fanCtrlUpdateCounter`. If you add a third
selector on this path, give it its own counter too.

## Board voltages (kext 3.44.0)

The same chips carry analog inputs, and the kext reads them for the Voltages
group in Settings > Sensors. The input reads are read-only; the only voltage
path writes are the VBAT monitor enable bit (bit 0 of its control register,
the same bit Linux sets at load) and the ITE bank register, which is saved and
put back (below).

### What the chip knows and what it does not

The chip knows its ADC step and which inputs it divides by two internally. It
does not know what the board wired to each input, or through which resistor
divider. So the kext publishes **raw ADC codes** and the per-input flags, and the
app does the rest:

- volts at the chip = code x step x (2 if the input is internally halved), the
  value the Linux drivers report;
- a board's rail = a formula from the board table
  (`Sources/RyzenStatus/Services/AMD/BoardVoltageTable.swift`, generated by
  `Tools/board-voltages.py`).

Without a chosen board the app lists the enabled inputs as `IN0`…`INn` at the
chip's scale, beside the chip's own name for the input. It never invents a rail
name.

### Registers and scaling, per family

All values come from the Linux drivers (register facts only, no code):

| Family | Inputs | Registers | Step | Halved inputs |
|---|---|---|---|---|
| NCT6106D, NCT6116D (`scale_in`) | 9 | bank 0, `0x00`–`0x05`, `0x07`–`0x09` | 8 mV | in2, in3, in7, in8 |
| NCT6122D/NCT6126D (`scale_in_6126`) | 10 | bank 0, `0x00`–`0x09` | 8 mV | in2, in3, in6–in8 |
| NCT6775F, NCT6776D/F (`scale_in`) | 9 | `0x20`–`0x26`, `0x550`, `0x551` | 8 mV | in2, in3, in7, in8 |
| NCT6779D, 6791D–6797D (`nct6775-core.c` `scale_in`) | 15 | bank 4, `0x480`–`0x48E` | 8 mV | in2, in3, in7, in8 |
| NCT6798D class (`scale_in_6798`) | 15 | same | 8 mV | in2, in3, in7–in11 |
| NCT6799D class | 18 | `0x480`–`0x48F`, `0x470`, `0x471` | 8 mV | in2, in3, in7–in11, in16 |
| NCT6681/NCT6683/NCT6687D (`nct6683.c`) | as firmware assigns | `0x100 + 2 x channel` | 16 mV | VCC, VSB, AVSB, VBAT |
| IT8686E/8688E/8689E (`it87.c`) | up to 13 | bank 0, `0x20`–`0x28`, `0x2F`, `0x2C`–`0x2E` | 12 mV | in7, in8, in9 |
| IT8665E | 10 | bank 0, `0x20`–`0x28`, `0x2F` | 10.9 mV | in7, in8, in9 |

The Nuvoton class comes from the chip id the way Linux takes it, masked with
`0xFFF8`: the base ids are `0xB470`, `0xC330`, `0xC450`, `0xC560`, `0xC800`,
`0xC910`, `0xD120`, `0xD280`, `0xD2A0`, `0xD350`, `0xD420`, `0xD428`, `0xD450`
and `0xD800`. Exact ids `0xD283` and `0xD284` are NCT6126 inside the `0xD280`
range, and `0xD428`–`0xD42F` is the NCT6798 class while `0xD800`–`0xD807` is
the NCT6799 class. That puts the ids this driver names `NCT6796D_ALT`
(`0xD428`) and `NCT6796DR` (`0xD42A`) with the NCT6798D, and the NCT6701D
(`0xD806`) with the NCT6799D. The app recognizes every stepping through the
same `0xFFF8` mask and names an unseen stepping by its Linux class. The
NCT67XX tachometers use Linux's conversion for each class: direct RPM registers
on NCT6779D and later, 13-bit counts on NCT6106/6116/6126/6776, and 16-bit
counts with the fan divider on NCT6775. LibreHardwareMonitor uses a flat 8 mV
for every input of every Nuvoton part; its board dividers are written for that
flat value, so the app applies them to the flat value too.

Which inputs exist:

- **Nuvoton**: every input, except VBAT (in8), which is listed only while bit 0
  of its VBAT control register turns its monitor on: `0x318` on NCT6106D,
  NCT6116D and NCT6122D/NCT6126D, and `0x5D` on the rest. Linux sets that bit at
  load (`nct6775_init_device`); this driver sets it at probe when clear, and
  again each pass if firmware cleared it across a sleep.
- **NCT668X**: the 32 monitoring channels are assigned by firmware through
  `MON_CFG` (`0x1A0 + channel`). Sources `0x60`–`0x76` are voltages. The map is
  read once, at probe. The NCT6687D on MSI boards is read the same way, as
  Linux's `nct6683` driver reads it, so the inputs keep the numbering the MSI
  lm-sensors configs use (in0 = +12 V through /12, in1 = +5 V through /5, in3 =
  DRAM through /2). The out-of-tree `nct6687d` driver reads the same
  registers (`0x120 + 2N` is monitoring channel 16 + N) with 1 mV of the low
  byte added, in its own fixed order; its numbering does not apply here.
- **ITE**: in0–in8 always. in9 (AVCC3) on the IT8665E, and on the others when
  global configuration register `0x2C` bit 0 is set (read at probe). in10–in12
  share their pins with temperature inputs 4–6 and are voltages only where
  register `0x77` puts that pin in voltage mode (field value 1); never on the
  IT8665E. The ITE parts other than the IT8689E are not in mainline Linux; this
  follows the `it87` driver at `github.com/frankcrawford/it87`.

### When the inputs are read

In `refreshFanTelemetryIfStale()`, right after the tachometers and inside the
same `beginAccess()`/`endAccess()` bracket, under `superIOLock`. No new timer.
The pass reads them only while selector 105 has been called in the last 5 s,
so with the Sensors page closed nothing is read. The first call after a pause
asks the pass to run at once, so the reply carries a fresh sample.

Each read is one byte, so it cannot tear. Nuvoton `readByte()` selects the bank
on every access, so bank 4 (voltages) and the fan banks never mix. On ITE the
voltage registers are in bank 0: `beginAccess()` always selects bank 0, with or
without SMBus bits to toggle, and `endAccess()` puts back the bank it found.

### Selectors

| Selector | Returns |
|---|---|
| 104 | 3 x uint64: number of inputs, chip id, ADC step in 10 µV units |
| 105 | 1 uint64 per input: bits 15:0 code, bit 16 sampled, bit 17 present, bit 18 halved |
| 106 | the chip's name for input N (`3VSB`, `VIN4`, or empty) |

All three are read-only and need no privilege.

### The board table

`Tools/board-voltages.py` parses LibreHardwareMonitor's
`SuperIOHardware.cs` (`GetIteConfigurationsB`, `GetNuvotonConfigurationD`) and
`Identification.cs` at a pinned commit, keeps the AMD boards and the rails
LibreHardwareMonitor shows, and writes the Swift table with the source line of
every board. A rail reads `V = v + (v - Vf) x Ri / Rf` with `v` the flat value.
Three boards LibreHardwareMonitor lacks come from lm-sensors configs, copied by
hand in the script; their factors apply to the Linux value. Only data is
taken, never code.

The board is picked automatically when OpenCore exposes the real board
(`oem-vendor`/`oem-board`, which the kext already reads for selector 16) and it
is in the table. Otherwise the user picks it once in the Voltages group.

### Verifying on hardware

The probe logs the input setup:

```sh
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "voltages"'
```

`NCT67XX NCT6799D voltages: 18 inputs, step 8 mV, VBAT control 0x5D on`, or
`IT8688E voltages: AVCC3 on, register 0x77 0x..`, or
`NCT668X voltages: N input(s) assigned by firmware`. With the board chosen,
compare CPU core, +12 V, +5 V, +3.3 V and the battery against the BIOS hardware
monitor page; without a board, 3VSB, VBAT and AVSB/3VCC should read about
3.3 V, 3.0 V and 3.3 V at the chip's scale.

## Board temperatures (kext 3.47.0)

The same chips read the temperatures of the board. A family lists its inputs in
the constructor and `updateTemperatures()` reads one signed byte for each, in
degrees Celsius.

| Chips | Inputs | Motherboard | CPU |
|---|---|---|---|
| NCT6779D to NCT6799D, NCT6701D | `SYSTIN` `0x490`, `CPUTIN` `0x491`, `AUXTIN0`-`3` `0x492`-`0x495`, `AUXTIN4` `0x496` (NCT6796D and later), `AUXTIN5` `0x4A2` (NCT6799D class) | `SYSTIN` | `CPUTIN` |
| NCT6775F, NCT6776 | `0x027`, `0x150`, `0x250`; `0x621`-`0x623` say which pin each one shows | `SYSTIN` | `CPUTIN` |
| NCT6106D, NCT6116D, NCT6126D | `0x010`-`0x015`; `0x0B0`-`0x0B5` say which pin | `SYSTIN` | `CPUTIN` |
| IT8665E | `TMPIN1`-`6` `0x29`-`0x2E`, one for each source in `0x21D`-`0x21F` | `TMPIN2` | `TMPIN1` |
| IT8686E, IT8688E, IT8689E | `TMPIN1`-`3`, and `4`-`6` where register `0x77` makes the pin a temperature | `TMPIN1` | `TMPIN3` |
| NCT6681D, NCT6683D, NCT6687D | the monitor channels whose source is `0x01`-`0x18` | not known | not known |

The registers are the ones Linux reads (`nct6775`, `it87`, `nct6683`). The
motherboard and CPU columns are what LibreHardwareMonitor shows on the boards it
lists: ASUS for the IT8665E, Gigabyte for the other ITE parts.

**Values that make no sense.** Only 1 to 124 C is a reading. Zero, a negative
value and the end of the scale report 0, "no reading". An input with nothing
wired to it can still read a believable number, and the chip gives no way to
tell: an `AUXTIN` or a `TMPIN3` that never moves is probably that.

**When they are read.** In `refreshFanTelemetryIfStale()`, in the same
`beginAccess()`/`endAccess()` bracket as the tachometers, once every 5 s, and
once at the probe. No new timer and nothing written: 3 reads on a Crosshair VII
Hero, 7 on an NCT6798D.

**Where they show.** `SMCAMDProcessor` publishes the motherboard's as `Tm0P`
and `Te0D`, only when the chip has one and it reads at boot. RyzenStatus already
lists `Te0D` as "System environment". Selector 107 returns every input, read
only and with no privilege, 24 bytes each: the name above (16 bytes), degrees
Celsius (uint32, 0 = no reading) and its role (uint32: 1 CPU, 2 motherboard, 0
not known). On a Crosshair VII Hero `TMPIN1` holds the CPU temperature this
driver writes there for the BIOS fan curves, so it is not a sensor of its own.

The probe logs one line for each input:

```sh
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "board temperature"'
```

## The board's embedded controller (kext 3.48.0)

Some ASUS boards have a second chip with sensors the Super I/O does not see,
the embedded controller. On a ROG Crosshair VII Hero it has the speed of the
AIO pump header, the current of the CPU's VRM, the VRM, chipset and `T_Sensor`
temperatures, and the water header (in, out and flow). `SuperIO/AsusEC.hpp`
reads them and never writes any.

**The controller is the firmware's**, so the driver reads it the way the
firmware's own ACPI method `AMW0.UPEC` does:

- the same two pairs of ports. `0x62`/`0x66` is the ACPI embedded controller
  protocol, `0x68`/`0x6C` the same with the commands `0x90` and `0x91`;
- the ACPI global lock around the whole pass. Inside macOS that lock keeps
  other ACPI code out. It does not reach System Management Mode: Apple's ACPI
  driver never sets the lock word the firmware shares, so `UPEC` run by macOS
  would have no more than this either;
- one byte is ever written, the bank of the next read, and bank 0 stays
  selected at the end.

Calling `UPEC` instead would be simpler, but it reaches the first pair through
the ACPI device `EC0`, which macOS has no driver for on a desktop, and reads
`0xFF` there.

| Sensor | Port | Bank, register | Unit | How sure |
|---|---|---|---|---|
| AIO pump | `0x68` | 0, `0xB6` `0xB7` | rpm | read by `UPEC` only |
| CPU current | `0x62` | 0, `0xF4` | A | read by `UPEC`, same in Linux |
| VRM | `0x62` | 0, `0x3E` | C | read by `UPEC`, same in Linux |
| Chipset | `0x62` | 0, `0x3A` | C | read by `UPEC`, same in Linux |
| `T_Sensor` | `0x62` | 0, `0x3D` | C | read by `UPEC`, same in Linux |
| Water in, out | `0x68` | 1, `0x0D` and `0x0B` | C | read by `UPEC`, same registers in Linux |
| Water flow | `0x68` | 0, `0xB4` `0xB5` | not stated | read by `UPEC`; Linux shows it as rpm |

The table comes from the DSDT inside the BIOS images 5901 and 6102, where the
method is the same, and the names from the firmware's own list of sensors.
Linux is the X470 table of `asus-ec-sensors`, whose list of boards has no
Crosshair VII Hero. An empty temperature header
is expected to read 216, which is out of range and gives "no reading".

**Which boards.** Only the ones in `AsusEC::knownBoard()`, by the exact names
in SMBIOS, and only when the firmware has `UPEC`, `REC1`, `REC2` and `WECB`.
On any other board nothing is created or touched. The Wi-Fi version of the
Crosshair VII Hero is another BIOS and has not been compared. With Apple's
`AppleACPIEC` loaded the first pair of ports is left alone.

**When it is read.** Never at rest. Selector 108 returns what the last pass
left, starts a pass if none is planned, and the passes stop 10 s after the last
call. They run every 2 s on a work loop of their own, never on the sensor timer
or in the caller, and the temperatures only in every third. Every wait has a
limit, and ten failures in a row end the reading until the next restart. The
boot argument `-amdnoec` keeps it off.

**Selector 108**, read only, no privilege: 32 bytes for each sensor, in the
order of the table. Name (16 bytes), value (int32), unit (uint32: 1 C, 2 rpm, 3
A, 4 flow), status (uint32: 0 no reading, 1 valid, 2 reads 0 and has not turned
since boot, most likely nothing connected) and age in ms (uint32, `0xFFFFFFFF`
never read). Scalar 0 is 1 while it reads, 2 with `-amdnoec`, 3 when the
firmware lacks the methods, 4 when the controller stopped answering.
`kIOReturnNoDevice` means the board is not in the list. A pump that stops after
it has turned is a valid 0.

`Tools/board-sensors.py` prints them. On a ROG Crosshair VII Hero (macOS 26.7.4,
2026-12-23) it reads the pump (about 3070 RPM), the CPU current, the VRM (42 to
45 C) and the chipset (48 to 49 C), also after a sleep. They have not been
compared with the BIOS screen yet.

### The board's name

The driver takes it from OpenCore's `oem-board` variable, which exists only with
bit 3 of `ExposeSensitiveData`. Without it, and with `UpdateSMBIOSMode=Custom`,
the firmware's own SMBIOS tables are still where they were and the device tree
points to them (`FirmwareBoard.hpp`). The log says which board was found:

```sh
/usr/bin/log show --last boot --predicate 'eventMessage BEGINSWITH "MB: "'
```

## Memory modules with a sensor (kext after 3.51.0, `-amddimm`)

Some memory modules have a temperature sensor: most DDR5 ones, in their hub,
and few DDR4 ones for desktops. They sit on the chipset's SMBus
(`0x0B00`), the bus that also holds what the BIOS needs to start the memory, so
`SuperIO/DimmSensors.hpp` is off without the boot argument `-amddimm`, and then:

- it only reads, at the addresses `0x50`-`0x57` (what a module is, and the DDR5
  sensor) and `0x18`-`0x1F` (the DDR4 sensor). The address is read back from
  the controller before each transaction starts;
- it never selects another bus port nor a page of the modules' information.
  With another port selected there is no reading;
- it takes the chipset's semaphore, as Linux does, which keeps the firmware
  out. **The semaphore does not separate two drivers of one system**, so before
  each pass it looks for another one: with Candela ram loaded, or any
  `IOSMBusController`, it leaves the bus alone until the next start;
- a read that does not finish in 50 ms is the last one.

As with the board's controller, nothing is read at rest: selector 116 returns
what the last pass left, passes run every 5 s on a work loop of their own, and
they stop 10 s after the last call and during sleep.

**Selector 116**, read only, no privilege: 16 bytes for each module with a
sensor. Slot (uint32, the module at `0x50` + slot), DDR generation (uint32, 4 or
5), thousandths of a degree Celsius (int32, 0 = no reading) and age in ms
(uint32, `0xFFFFFFFF` never read). Scalar 0 is 1 while it reads, 2 when another
driver has the bus, 3 when no module has a sensor, 4 when the bus does not
answer. `kIOReturnNoDevice` without the boot argument. Selectors 112 to 115
stay free, because a test version of this driver used them for something else.

It has been tested against a model of the controller only, never on hardware.

## The enable register after a sleep (NCT6791 and later)

Register `0x30` of the logical device says which parts of the chip run. The
driver keeps what it read there when it found the chip. After a wake it compares,
and logs when something is missing. With the boot argument `-amdsioenable` it
also switches on again what was on before, and never switches anything off. It
does that before it takes a fan again. Not tried on hardware.

## NCT6687D on MSI boards (kext 3.44.0)

MSI's AMD boards from B450 to X870 (MAG B550 TOMAHAWK, B550-A PRO, X570 and
B650 TOMAHAWK and most others) carry a Nuvoton NCT6687D. It is an NCT668X:
same logical device `0x0B`, same EC window at the base in `0x60`/`0x61`, same
page/index/data access. `ISSuperIONCT668X::getDevice()` takes it by the id
Linux uses, `0xD590` under the `0xFFF0` mask (LibreHardwareMonitor lists
`0xD592`, the same id with its revision). It logs:

```
NCT668X chip identified (id 0xD592)
NCT6687D: default fan map, fans read-only
```

**Tachometers.** Eight, read as 16-bit RPM like the other NCT668X parts:
CPU, pump, then system fans 1–6. The default map is `0x140 + 2i`, with duty at
`0x160 + i`. MSI's NCT6687D-R boards (the B840, B850 and X870 series) move
system fans 1–6 to `0x15E` down to `0x154`, with duty at `0xE05` down to
`0xE00`. Linux's `nct6687d` driver picks that map from the DMI board name, and
so does the kext, from the board name it already reads (OpenCore `oem-board`,
or the platform's): `kALT_FAN_BOARDS_6687` holds that driver's list for the
AMD chipsets, matched as a substring as DMI matches are. With no board name,
the default map is used. That map is right for every plain NCT6687D. On a
B840/B850/X870 board whose name OpenCore hides, system fans 1–6 read 0 rpm.

**Read-only.** MSI's EC takes fan commands through a request handshake
(`0xA01`), and the NCT6687D-R through a curve engine with its own lock
(`0xCF8`). Neither has been checked against hardware here, so this chip's fans
stay with the BIOS: `isFanControlReadOnly()` is true. `overrideFanControl()`
and `setDefaultFanControl()` write nothing. Selector 95 (manual duty),
selector 97 with a non-zero argument, and selector 102 with a curve answer
`kIOReturnUnsupported`, so the app shows the refusal instead of a duty that
never landed. Auto and "back to BIOS" requests succeed, because that is
already the state.

**Voltages.** See the NCT668X rows above. The MSI lm-sensors configs, written
for Linux's `nct6683`, give the board table its MAG B550 TOMAHAWK and B550-A
PRO entries.

## Verifying a change

Nothing in this layer is covered by CI. `*.xcodeproj` is gitignored, so a clean
clone cannot build the kext at all and the CI workflow never tries. Every change
here is validated by hand on the maintainer's machine.

Two rules that exist because breaking them cost real time:

**Bump the kext version before testing, not after.** Two different binaries
carrying the same version number are indistinguishable to `kextstat`, and then a
failed probe cannot be told apart from the old binary still being loaded. The
version bump is a debugging tool, not a release step. `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION` live in
`SMCAMDProcessor_Source/Config/Version.xcconfig`; the kext `Info.plist` files
reference them, so never edit the plists.

**Confirm what actually loaded.** `kextstat | grep -i ryzen` before believing any
measurement. On a machine with more than one EFI partition, the one you edited is
not necessarily the one that booted.

Then read duty and RPM:

```sh
./build/RyzenStatus --sensors
```

Note that `--sensors` is not a passive observer. It opens and closes a user
client. Since kext 3.42.0, closing it hands back only the fans that client set,
and `--sensors` sets none; older kexts release **all** fans to BIOS control at
that point, which destroys any probe state, and write a `clientClose released`
line to the log. It also advances the rate-limit counters itself, which means it perturbs the very
cadence it is measuring. Use it before and after a probe, never in the middle —
read live values from the app's UI instead.

## Known gaps

Ranked, and honest about what has been reproduced:

- **ITE tachometer readings are not validated.** Unlike the Nuvoton drivers,
  which reject `0xFFFF` and anything above a plausibility ceiling and track a
  per-fan validity flag, `ISSuperIOIT86XXEFamily::updateFanRPMS()` collapses
  stopped, unconnected, and garbage into the same `0`, retains no last-good
  value, and lets unvalidated samples poison `fanPeakRPMs`.
- **`activeFansOnSystem` is hardcoded to 6** for every ITE part
  (`ISSuperIOIT86XXEFamily.cpp`), where Linux derives fan presence from
  configuration bits and can skip channels. A board with five wired headers gets
  a sixth phantom channel.
- **The constructor mutates the chip before any privilege check**:
  `writeByte(0x0c, readByte(0x0c) | 0x3f)` enables 16-bit tachometer mode for all
  six channels at load time, with no gate.
- **`getFanRPMValid()` returns the base-class `true` for ITE**, because ITE
  tracks no validity. That is deliberate and preserves existing behaviour, but it
  means the rotor-start floor treats an ITE tachometer as trustworthy when it is
  not.
