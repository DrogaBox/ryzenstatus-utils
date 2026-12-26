# GPU: AMD Radeon RX 6000 parts

This folder holds the plug-ins, kexts, installers and tests that RyzenStatus ships for AMD
Radeon RX 6000 cards. It keeps its own license (MIT, see [License](#license)); the rest of
the repository is GPL-3.0-or-later.

Hardware AV1 and VP9 decoding, and full-speed hardware encoding, for AMD Radeon RX 6000
graphics cards on macOS running on a PC (OpenCore, x86_64).

macOS ships a working driver for the Radeon RX 6800, 6800 XT and 6900 XT, but leaves part
of the card's video engine (VCN) unused or badly configured. This folder fills those gaps
without replacing any Apple driver:

| Part | What you get | How |
|---|---|---|
| **Decoders** (`decode/`) | Safari and Chrome play AV1 and VP9 video (YouTube up to 4K60 and 8K) on the GPU instead of the CPU | Two of macOS's VideoToolbox plug-ins that send AV1 and VP9 to the card's video engine through Apple's own driver |
| **Encoding fix** (`encode/`, optional) | Hardware HEVC/H.264 encoding at full speed: OBS at 4K60 without repeated frames, sizes wider than 4096 without GPU stalls | A small kernel extension for Lilu (a kext OpenCore loads, 1.7.0 or newer) that keeps the video engine's clocks up while encoding and starts the engine again if it hangs, and a service that corrects two settings in Apple's encoder process |
| **GPU sensors** (`sensors/`, optional) | Edge, memory and VR temperatures, voltages, throttling, video and fabric clocks, and PCIe link | A Lilu kernel extension that publishes the readings Apple's AMD driver already takes and hides, and `gpusensors` to print them |
| **JPEG decoder** (`jpeg/`, optional, macOS 26.7.3 only) | Motion JPEG (webcam recordings, camera clips) decoded on the GPU in apps that use VideoToolbox | A Lilu kernel extension that starts the card's JPEG block, which Apple's driver carries but never uses, and a VideoToolbox plug-in for `jpeg` and `dmb1` |
| **Installer app** (`installer/`, optional) | Graphical front end for checking, installing, updating and removing each part | A SwiftUI app for the command-line tools in `install/` |

## Before you start

- **What it changes:** the decoders go into macOS's sealed system volume (needs `csrutil authenticated-root disable` from Recovery; see [install/README.md](install/README.md)); the kexts go into your OpenCore EFI after Lilu 1.7.0 or newer.
- **Code trust:** AMFI is macOS's check that only trusted code loads, and the decoder plug-ins are ad-hoc (signed with no certificate). You need one of AMFIPass (a third-party kext many hackintoshes run that relaxes AMFI), VCNVTLoader (built here), or plug-ins signed with a CA (a certificate authority) of your own that this Mac already trusts.
- **Encoding service (optional):** needs SIP Debugging Restrictions off (bit `0x4` of `csr-active-config`); see [encode/README.md](encode/README.md).
- **Risks:** keep a USB stick that boots your previous EFI; only validated macOS builds run, because a wrong message to the video engine can hang the GPU until a reboot.

Not affiliated with AMD or Apple. AMD and Radeon are trademarks of Advanced Micro Devices,
Inc.

## Status

| Component | Version | Run on a GPU |
|---|---|---|
| AV1 decoder (`decode/av1/`) | 0.3.17 | 0.3.14 on RX 6800 XT (Tahoe 26.7.4, 242 of 244 libaom test vectors bit-exact, 2 refused); 0.3.11 on RX 6900 XT (Tahoe 26.7.3, user report); 0.3.3 on RX 6800 XT (Tahoe 26.7.3); 0.1 on RX 6900 XT (Sequoia 15.8.2) |
| VP9 decoder (`decode/vp9/`) | 0.3.17 | 0.3.14 on RX 6800 XT (Tahoe 26.7.4, 304 of 318 libvpx test vectors bit-exact, 13 refused, 1 damaged on purpose); 0.3.11 on RX 6900 XT (Tahoe 26.7.3, user report); 0.3.3 on RX 6800 XT (Tahoe 26.7.3); 0.2 on RX 6900 XT (Sequoia 15.8.2) |
| Loader kext (`decode/loader/`) | 1.1.6 | RX 6800 XT (Tahoe 26.7.3) with AMFIPass off; RX 6900 XT (Tahoe 26.7.3, no AMFIPass, user report); not run on Sequoia |
| Encoding fix kext (`encode/kext/`) | 1.5.9 | RX 6800 XT (Tahoe 26.7.3); 1.2.1 reported on RX 6900 XT (Sequoia 15.8.3); Navi 23 static only |
| Encoding fix service (`encode/tool/`) | 1.5.9 | RX 6800 XT (Tahoe 26.7.3; FaceTime encoder part in a test process); 1.2.1 reported on RX 6900 XT (Sequoia 15.8.3); cc decoder part run with an iPhone camera on RX 6900 XT (15.8.2); llrc only run on 26.7.3; widedec (HEVC decode wider than 4096, off by default) only run on an RX 6800 XT (26.7.4) |
| GPU sensors kext (`sensors/`) | 0.10.2 | 0.8.0 on RX 6800 XT (Tahoe 26.7.3); 0.9.4 has readings on RX 6900 XT (Tahoe 26.7.3, user report); 0.9.6 and 0.10.0 on RX 6800 XT (Tahoe 26.7.4): readings and the app's undervolt, for 0.10.0 also across a sleep; 0.10.0 has not held a power limit and an undervolt together on a card yet; 0.10.1 and 0.10.2 not run on a card; 0.9.5 not run on a card |
| JPEG decoder kext (`jpeg/`) | 1.0.4 | RX 6800 XT (Tahoe 26.7.3), one product test (1.0.2 code); other builds checked statically only |

Full test results, dates and what has never been tried are in [docs/status.md](docs/status.md).

## Supported hardware and macOS

- **Cards:** Radeon RX 6800, RX 6800 XT, RX 6900 XT (Navi 21). Also expected to work,
  never run: RX 6950 XT and RX 6900 XT XTXH when OpenCore presents them as `0x73BF`. See
  [docs/hardware.md](docs/hardware.md) for other RX 6000 cards and why most are out.
- **macOS:** the decoders run on Sequoia 15.8.2 to 15.8.5 and on Tahoe 26.7.1 to 26.7.5;
  the encoding fix on Sonoma 14.8.9 and 14.8.10, Sequoia 15.8.2 to 15.8.5 and Tahoe 26.7.3 to 26.7.5
  (`install/validated-builds.json`; on Sonoma only the encoding fix, not run on a GPU there). 14.8.10, 15.8.4,
  15.8.5 and 26.7.5 were checked against Apple's files and have not run on a GPU yet. Every part
  checks that the Apple code it works with is the one it was made for and stays off otherwise,
  so a macOS update can switch a feature off but cannot make it misbehave.
- **x86_64 only.** There is nothing here for Apple silicon.

## Build and test

Needs the Xcode Command Line Tools. Nothing below installs anything or touches the GPU.

```bash
tools/bootstrap.sh     # fetches the pinned kext SDK and test config into deps/ (once)
./build.sh             # builds the decoders, the loader kext, the GPU sensors and the encoding fix
tests/run.sh           # every test that needs no GPU
```

More in [docs/building.md](docs/building.md) and [docs/testing.md](docs/testing.md).

## Install

Build first (`./build.sh`); nothing in `install/` builds anything. Read
[install/README.md](install/README.md) first, and keep a USB stick that boots your previous
EFI.

```bash
install/check.sh                                        # look at this Mac; changes nothing
install/install.sh plan [--with-encoder] [--with-sensors]
sudo install/install.sh [--with-encoder] [--with-sensors] [--efi diskNsM]
```

Or build and open the installer app: `zsh installer/build.sh`, then open the app it writes
to `installer/build/` (see [installer/README.md](installer/README.md)).

After the reboot, run `install/check.sh`: it should say `Overall: working.`
Per-part commands (`decoders.sh`, `loader.sh`, `encoder.sh`, `sensors.sh`) are in
[install/README.md](install/README.md).

## Undo

```bash
install/undo.sh --dry-run                 # list what would be removed; changes nothing
sudo install/undo.sh [--efi diskNsM]      # remove all installed parts, then reboot (--yes skips the prompt)
```

If the Mac does not boot, start from your rescue USB EFI, or add
`-vcnflooroff -vcnvtoff -gpusensoff` to OpenCore's `boot-args`. More recovery options are
in [install/README.md](install/README.md#undo-everything).

## Repository layout

| Folder | What it is |
|---|---|
| `decode/` | The two decoder plug-ins: `av1/`, `vp9/`, the code they share in `common/`, the kext that lets them load without AMFIPass in `loader/`, and their tests |
| `encode/` | The encoding fix: `kext/`, the service in `tool/`, a test encoder in `vtenc/`, its scripts and tests |
| `sensors/` | The GPU sensors: a kext that publishes the readings the driver takes and hides, and `gpusensors` to show them |
| `jpeg/` | The JPEG decoder kext; its VideoToolbox plug-in is in `decode/jpeg/` |
| `install/` | Command-line installers and the list of validated macOS builds |
| `installer/` | Graphical installer app (SwiftUI front end for `install/`) |
| `tools/` | Dependency bootstrap, the repository cleanliness check, formatting, binary comparison, driver validation helpers |
| `tests/` | The test suite that needs no GPU, and the list of public test streams it downloads |
| `docs/` | [How it works](docs/how-it-works.md), [building](docs/building.md), [testing](docs/testing.md), [hardware](docs/hardware.md), [status](docs/status.md), [what to do when macOS updates](docs/macos-updates.md) |

## Safety

- A wrong message to the video engine can hang the GPU until a reboot. That is why every
  part refuses to run on a driver build it was not validated against, and why the test
  programs that reach the GPU must be armed by hand.
- If the video engine hangs anyway, the encoding fix's kext starts it again once Apple's driver
  has given it up, and switches video off until the next restart when it does not come back,
  so that the desktop goes on. This has only run on a made-up engine, never on a real hang;
  [encode/README.md](encode/README.md#when-the-video-engine-hangs) says what it does.
- Each kernel extension has its own off switch in boot-args (`-vcnflooroff`, `-vcnvtoff`,
  `-gpusensoff`).
- The decoder plug-ins are not signed by Apple, so macOS has to be told to accept them.
  There are three ways (AMFIPass, plug-ins signed with a CA of your own that the Mac trusts,
  or the loader kext here, which accepts only these plug-ins); [decode/loader/README.md](decode/loader/README.md)
  says which one fits your Mac. The install guide says which settings each feature needs
  and what they cost.

## Credits

Written by DrogaBox. Izzy ([wh0ami7](https://github.com/wh0ami7)) published and maintained
the decoders as *vcn-video-decoders*, tested them on an RX 6900 XT and wrote most of the
input checks in the parsers. warick tested the encoding fix on an RX 6900 XT and on Apple
Silicon Macs; his OBS reports at 5K and 8K led to the *async* fix. Third-party material is listed in [NOTICE.md](NOTICE.md).

## License

MIT. See [LICENSE](LICENSE) and, for what others wrote, [NOTICE.md](NOTICE.md). The rest of
RyzenStatus is GPL-3.0-or-later; the MIT license of this folder is compatible with it.
