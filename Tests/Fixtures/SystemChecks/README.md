# System check fixtures

Recorded on a test machine with three XHCI controllers (AMD chipset, AMD
CPU and ASMedia), a Realtek ALC1220 on an AMD HD Audio controller, two USB
audio interfaces and a DisplayPort monitor, macOS 26.7.3 (25G342), on
2026-12-08. Used by `SystemChecksTests`.

- `usb-tahoe-usbtoolbox.plist`: for each controller, its PCI parent node as
  `ioreg -a -r -n <name> -d 4 -l -w0` prints it, cut to the keys the check
  reads (`ports`, `port-count`, `kUSBSleepPortCurrentLimit`,
  `kUSBWakePortCurrentLimit`, `UTB Version`, the port nodes and the USB
  devices on them, with their product names). The map was merged by
  USBToolBox 1.2.0, so every port carries both key sets.
- `usb-truncated.plist`: not a property list, for the unreadable case.
- `kmutil-showloaded-tahoe.txt`: `kmutil showloaded`, header plus the USB,
  audio and Lilu rows.
- `audio-hdef.plist`: the HDEF node (`ioreg -a -r -n HDEF -d1 -l -w0`),
  cut to `layout-id`, `alc-layout-id`, `model`, the PCI IDs and class.
- `audio-hdauniversal-devices.plist`: both `HDAUniversalDevice` nodes (the
  analog one and the GPU's digital one), cut to the role, codec ID, engine
  name and manufacturer.
- `audio-spaudio-usb-dp.json`: `system_profiler SPAudioDataType -json`,
  whole. The default output is a virtual equalizer device.
- `pmset-log-tahoe-nosleep.txt`: `pmset -g log` over seven days without a
  single sleep: every row except Assertions rows, plus the first Assertions
  rows of a few processes (54,960 Assertions rows were left out). Third-party
  app names were replaced (Studio, Editor).
- `pmset-assertions-tahoe.txt`, `pmset-settings-tahoe.txt`: `pmset -g
  assertions` and `pmset -g` at the same moment, with the same app names
  replaced.
- `pmset-log-synthetic-sleeps.txt`: written by hand in the `pmset -g log`
  format to cover what the recorded week lacks: sleeps, full and dark wakes
  with different reasons, three sleeps under a minute, a sleep failure,
  scheduled wake requests and a non-sleep assertion.
- `pmset-log-empty.txt`: a log with only its first line.
