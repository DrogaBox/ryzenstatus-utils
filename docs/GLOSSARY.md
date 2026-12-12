# Glossary

The AMD terms the app and these docs use, one line each. They describe what the term means in RyzenStatus; AMD's own documents go deeper.

## Power limits

| Term | What it means here |
|---|---|
| PPT | Package Power Tracking: the limit on the power the whole processor package may draw, in watts. |
| TDC | Thermal Design Current: the current the voltage regulators may supply for a sustained time, in amps. |
| EDC | Electrical Design Current: the peak current the voltage regulators may supply for short bursts, in amps. |
| STAPM, fast and slow limits | The APU equivalents of PPT: a sustained power limit tied to the laptop's skin temperature, and two shorter-term limits above it. |
| Tctl | The temperature the processor uses for its own fan and throttling decisions. On some older Ryzen models it reads higher than the real die temperature by a fixed offset. |
| cHTC | A custom temperature limit: the processor slows down to stay below it. |

## Boost and overclocking

| Term | What it means here |
|---|---|
| PBO | Precision Boost Overdrive: lets boost run past the stock power and current limits. The PBO scalar sets how far and how long boost may hold higher voltages while doing so. |
| Curve Optimizer | Shifts each core's voltage curve down (undervolt) or up, in steps. A negative value means less voltage at the same clock. |
| OC mode | Manual overclocking: instead of boost, the cores run at clocks you set, for all cores or per CCD, with a voltage you set. |
| Boost ceiling | The highest clock boost may reach. |
| P-states | Fixed clock and voltage steps on older Ryzen (Zen 1 and Zen 2). Newer processors use CPPC instead. |

## Energy and idle

| Term | What it means here |
|---|---|
| CPPC | Collaborative Processor Performance Control: the processor picks its own clocks inside limits the operating system gives it. |
| EPP | Energy Performance Preference: a hint from 0 (fastest) to 255 (most frugal) that the processor uses when it picks its clocks. RyzenStatus sends it through the CPPC registers, or through ACPI (PCC) on processors that publish CPPC only there. |
| Auto EPP | RyzenStatus's own switching between the Eco, Balance and Performance presets by how busy the processor is. |
| CC6, deep idle | The deepest sleep state of an idle core. "Deep idle" in the app means letting idle cores enter it, which saves power and heat at idle. |

## Inside the processor

| Term | What it means here |
|---|---|
| SMU | System Management Unit: the small processor inside the CPU that owns power limits, boost and clocks. Power limits, PBO, Curve Optimizer and OC mode are messages to it; EPP and deep idle are not. |
| PM table | A block of readings the SMU publishes (power, currents, clocks, voltages). Its layout differs by processor family and firmware. |
| CCD | Core Complex Die: one chiplet with its own cores and L3 cache. A Ryzen 9 has two; most smaller desktop models have one. |
| Infinity Fabric | The link between the CCDs and the rest of the processor. Data passing from one CCD to the other crosses it, which takes longer than staying inside one CCD. |
| 3D V-Cache | Extra L3 cache stacked on one CCD of X3D processors. |

## On the board

| Term | What it means here |
|---|---|
| Super I/O | The chip on the motherboard that owns the fan headers: it measures fan speed (RPM) and sets fan duty (PWM). [docs/SUPERIO.md](SUPERIO.md) lists the chips the kext reads. |
| PWM | The duty a fan is driven at, from 0 to 100 % (0 to 255 inside the kext). |
