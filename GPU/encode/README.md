# VCNEncodeFix

Faster, glitch-free HEVC/H.264 hardware encoding on AMD Navi 21 GPUs (RX 6800, 6800 XT,
6900 XT; RX 6950 XT and RX 6900 XT XTXH are also expected to work when OpenCore presents
them as `0x73BF`, never run; see [docs/hardware.md](../docs/hardware.md)) in macOS
hackintoshes with OpenCore. Fixes the slow or stuttering OBS recordings at 4K60 and above.

macOS's hardware encoder for AMD leaves four things wrong on these cards:

| Problem | What you see | Fixed by |
|---|---|---|
| The video engine (VCN) is never asked for clocks, so it often stays at its lowest speed (362 instead of 1400 MHz) for the whole recording | 3840x4320 and similar sizes encode at about 10 fps; OBS falls behind and takes a minute to stop | **VCNEncodeFloor.kext** (kernel half) |
| The encoder never selects a speed preset, so the VCN runs its slowest default mode | 4K60 in OBS repeats about half of the frames ("skipped frames due to encoding lag") | **vcnencodefix** service (user-space half) |
| Every HEVC frame runs a small GPU statistics job sized by the width; above 4096 pixels wide it asks the GPU for more threads per group than it allows | Widths like 5120 or 7680 stall the GPU for seconds per frame; screen glitches | **vcnencodefix** service |
| Each HEVC frame call returns only after that frame is fully encoded, so the app prepares the next frame while the GPU waits | 5120x2880 encodes at 48 fps and 7680x4320 at 22 fps, so 5K60 in OBS cannot keep up | **vcnencodefix** service (*async*, from 1.4.0) |

Measured on an RX 6800 XT, macOS 26.7.3, OBS 33.0.1 (HEVC, 30 s recordings):

| Recording | Before | With VCNEncodeFix |
|---|---|---|
| 3840x2160 @ 60 fps, 40 Mbps | 55 % of frames repeated | 0.3 % repeated |
| 3840x4320 @ 30 fps, 60 Mbps | about 10 fps encoded, 60 s to stop | real time, 0 repeated, 0.5 s to stop |
| 5120x2160 @ 30 fps, 60 Mbps | GPU stalls for seconds at a time, screen glitches | real time, 0 repeated, no GPU errors |
| VideoToolbox, 3840x2160, as fast as possible | 72 fps | 99 fps |
| VideoToolbox, 3840x4320, CPU-filled frames | 95 ms per frame | 22 ms per frame |
| VideoToolbox, HEVC 5120x2160, as fast as possible | GPU stalls for seconds per frame | 67 fps, no GPU errors |

In OBS, "skipped frames due to encoding lag" means OBS re-sent the previous picture because the encoder was busy:
the file has every frame, but those are duplicates. That number is the one to watch.

From 1.4.0 the service also lets the HEVC encoder take the next frame while the GPU is still encoding the previous
one (*async*). Measured the same evening on the same RX 6800 XT (macOS 26.7.3) through macOS's encoder process, with
the service installed with and without `--no-async`; VideoToolbox, every frame copied into one of the encoder's own
buffers (as OBS does), as fast as possible:

| VideoToolbox, HEVC | Without async | With async |
|---|---|---|
| 3840x2160, 50 Mbps | 83 fps | 106 fps |
| 5120x2880, 60 Mbps | 48 fps | 62 fps |
| 5120x2880, 60 Mbps, one frame every 1/60 s | 48 fps (falls behind) | 60.6 fps |
| 7680x4320, 40 Mbps | 22 fps | 28 fps |

With the same 8 buffers reused untouched the rate barely changed (3840x2160: 105 and 107 fps). In OBS 33.0.1 with
async (HEVC, 40 Mbps): 5120x2880 @ 60 fps repeated 31 of 1210 frames, all in the first 2 s; 7680x4320 @ 25 fps 6 of
380, also in the first 2 s; 7680x4320 @ 30 fps still falls behind (370 of 493 repeated), as the encoder tops out
near 28 fps.

From 1.3.0 the service also fixes video calls (*cc*):

| Problem | What you see | Fixed by |
|---|---|---|
| Continuity Camera (an iPhone used as the Mac's camera) and FaceTime calls ask for the "FaceTime" HEVC decoder, which the AMD driver refuses | the video works, but the HEVC stream is decoded by the CPU; the log shows `[HEVC] GVA ERROR: Couldn't set the stream resolution` | **vcnencodefix** service (*cc*) |
| On a Mac Pro (MacPro7,1) or iMac Pro (iMacPro1,1) SMBIOS, FaceTime's encoder is sent to the T2 chip, which a hackintosh does not have | no outgoing video in FaceTime; the log shows `No bridgeOS device available` and `Failed to create remote video encoder with usage 42 on macOS, err = -18!` | **vcnencodefix** service (*cc*) |

From 1.5.0 the service can also give chosen apps (Chrome, Discord, WhatsApp) the GPU's H.264 encoder for video calls,
with a rate control that follows the call's bitrate (*llrc*). It is off unless you turn it on: see
[Low-latency H.264 for chosen apps](#low-latency-h264-for-chosen-apps-llrc).

From 1.5.6 it can also let the GPU decode HEVC wider than 4096, such as 5K, 6K and 8K video, which macOS decodes on the
CPU with these cards (*widedec*). It is off unless you turn it on: see
[Hardware decode of wide HEVC](#hardware-decode-of-wide-hevc-widedec).

## Requirements

- A Navi 21 GPU (device ID 0x73A0-0x73AF or 0x73BF). Tested here on an RX 6800 XT; testers have run it on an RX 6900 XT.
- macOS **14.8.9 (23J631)**, **14.8.10 (23J643)**, **15.8.2 (24H232)**, **15.8.3 (24H241)**, **15.8.4 (24H326)**,
  **15.8.5 (24H350)**, **26.7.3 (25G342)**, **26.7.4 (25G422, 25G429)** or **26.7.5 (25G450)**. 26.7.3
  was run here on a GPU; testers ran preset and wide on 15.8.3 and report async at 5K60 in OBS on Sequoia and Tahoe
  (RX 6900 XT). The rest was checked in IDA (same code and offsets) and with the CPU test of the wide patch. cc stays
  off on 14.8.9, 14.8.10 and 26.7.4's 25G422 (their VideoProcessing is not in its table). Every part
  checks the exact build of the Apple file it changes and stays off on any other build, so a macOS update cannot break
  anything; it only switches the fix off until a new version supports it.
- OpenCore with **Lilu 1.7.0 or newer** (for the kext).
- For the service: **SIP Debugging Restrictions** off (bit `0x4`, `CSR_ALLOW_TASK_FOR_PID`,
  in `csr-active-config`). The service patches Apple's encoder process the way a debugger
  does, and macOS refuses that even to root while this restriction is on: the log then
  shows `task_for_pid failed ((os/kern) failure)` and `vcnencodefix status` says
  `access REFUSED`. Check with `csrutil status`. To change it in OpenCore:
  1. Under `NVRAM > Add > 7C436110-AB2A-4BBB-A880-FE41995C9F82 > csr-active-config`, add
     `0x4` to the first byte of your current value (for example `03080000` becomes
     `07080000`; `67080000` and `FF0F0000` already have it).
  2. List `csr-active-config` under `NVRAM > Delete` for the same GUID (or reset NVRAM once).
  3. Reboot.

  The trade-off: root processes can then attach to system processes, as debuggers and
  dtrace do. The kernel half does not need this.
- Administrator access (sudo).

## Install

The zip instructions below are for the standalone release; in this repository use
`install/encoder.sh` (see [install/README.md](../install/README.md#the-encoding-fix)).

Download and unpack `VCNEncodeFix-<version>.zip`, open Terminal and `cd` into the folder.

1. **Service** (preset, wide-size and 10-bit HEVC fixes; active immediately, no reboot):

   ```
   sudo ./install.sh
   ```

2. **Kernel extension** (clock floor; needs a change in your OpenCore EFI and a reboot). Mount the EFI partition
   OpenCore boots from, then point the installer at it:

   ```
   diskutil list | grep EFI
   sudo diskutil mount disk1s1          # your EFI partition
   sudo ./install.sh --efi /Volumes/EFI # its mount point
   ```

   This copies `VCNEncodeFloor.kext` to `EFI/OC/Kexts` and adds one entry at the end of `Kernel > Add` (after Lilu).
   The installer first saves a copy of your config as `config.plist.backup-<date>-<time>-pre-vcnencodefix` next to it, and
   checks afterwards that the file equals the original plus that one entry. Then reboot.

   Keep a way to boot another EFI (a USB stick with your previous EFI) in case something goes wrong; restoring the
   backup over `EFI/OC/config.plist` undoes the change.

### Versions of the two halves

The service and the kext never talk to each other, so any 1.2.x service works with any 1.2.x kext: updating the
service alone is fine (the service 1.1.0 was installed and tested on the GPU here while the kext was still 1.0.1). A new
kext only takes effect after a reboot, and every change to its code (1.2.4 and 1.2.5 are) has to be booted once before it
counts as tested.

## Check that it works

```
./doctor.sh          # what is installed and active (sudo ./doctor.sh also shows each encoder process)
./test.sh            # two short encodes with reference numbers; writes a report to reports/
./test.sh --wide     # adds one 5120x2160 HEVC encode (only runs if the fix is confirmed active)
```

A healthy doctor output shows `VCNEncodeFloor: loaded <version>, active: encode`, the service `running`, and
`preset`, `wide`, `cc` and `hevc10` as `available` (`llrc` and `widedec` are `off` unless installed with `--llrc` and
`--widedec`).

To check the cc fix: start the iPhone camera in any app, or a FaceTime video call, then

```
grep -E "ContinuityCaptureAgent|avconferenced|AirPlayXPCHelper" /var/log/vcnencodefix.log | tail -4   # "cc: patched (...)"
/usr/bin/log show --last 3m --predicate 'eventMessage CONTAINS "VCPDec" OR eventMessage CONTAINS "VCPEnc" OR eventMessage CONTAINS "bridgeOS"' | grep -E "Created|unsuccesful|GVA ERROR|bridgeOS"
```

`Created HW video decoder` and `Created video encoder with usage 42 on macOS` are the fix working; `[HEVC] GVA
ERROR: Couldn't set the stream resolution` or `No bridgeOS device available` mean it did not. `build/obj/ftenc_test`
(built by `build.sh`, run by hand) shows the encoder part without a call: it asks VideoProcessing for FaceTime's
encoder before and after writing the patch in its own process only.

## Uninstall

```
sudo ./uninstall.sh                      # removes the service
sudo ./uninstall.sh --efi /Volumes/EFI   # also removes the kext and its config entry (with a backup), then reboot
```

Apps that are open keep the fix until you quit them; the kext stays loaded until the next reboot.

## Options

- `sudo ./install.sh --preset balance` (or `quality`): a slower preset with better quality per bit than `speed`.
  The default `speed` is the one measured above; the others were not measured.
- `sudo ./install.sh --no-wide`, `--no-preset`, `--no-async`, `--no-cc` or `--no-hevc10`: install with one of the five
  service fixes off.
- `sudo ./install.sh --llrc` or `--llrc=<apps>`: also low-latency H.264 for those apps (off by default; see the next
  section). `install.sh` keeps only the options of its last run, so give your other options again each time.
- `sudo ./install.sh --widedec`: also hardware decode of HEVC wider than 4096 (off by default; see
  [its section](#hardware-decode-of-wide-hevc-widedec)).
- `sudo ./install.sh --allow-older`: put in this package's service and kext also when newer ones are installed.
  Without it the newer ones stay as they are, the service with its own options.
- Boot arguments for the kext: `-vcnflooroff` turns it off; `-vcnrecoveroff` leaves a hung video engine to Apple's
  driver and `-vcnpoweroff` how it is turned on and off (see [the next section](#when-the-video-engine-hangs)); `-vcnfloorall` also applies the floor to hardware
  *decoding* (not tested); `vcnfloor=N` replaces the floor value the kext requests (default 132297; 0 is ignored;
  only the default was measured); `-vcnhevc10` (off by default; with the service's `hevc10` fix it gives a correct 10-bit picture, measured on 26.7.3, see `hevc10` below) prepares
  `IOGVAHEVCEncode` = `"2"` and profile 2 (HEVC Main10) in `IOGVAHEVCEncodeCapabilities` on supported AMD
  accelerators, and with the 1.2.6 kext publishes Main10 only while the running `vcnencodefix` service reports the `hevc10` driver patch active through `hw.vcnhevc10` (waiting at `waiting for vcnencodefix service` or restoring the originals at `off: service says the driver patch is not active` if the macOS build is not validated, `--no-hevc10` is set, or the service stops; needs the 1.2.6 kext on the EFI and a reboot, and without the new kext nothing changes). Its state is in `VCNHEVC10` on `IOResources`; `-vcnfloordbg` and `-vcnfloorbeta` are
  Lilu's usual debug and newer-macOS switches.

## When the video engine hangs

macOS notices a hang by itself: it gives up a video job that makes no progress for some seconds, Apple's driver stops the
queue the job was in and sends the work again, with the jobs of the program that hung marked as empty. But the video part
of the driver throws an empty job away without saying that it is done, and nothing ever starts the queue again. So the
same job hangs again a few seconds later, and again. While that lasts the desktop waits too, and after some minutes the
Mac restarts by itself. That happened on an RX 6800 XT on 2026-12-23, without this version: 51 resets in six minutes for
one job.

From 1.5.7 the kext finishes those empty jobs, so the second round does not happen. It also stops the other queues of the
engine, which is what cuts its power, and starts again all that were running. The program whose video hung the engine
loses that video, and the work of the others is sent again.

If the engine does not come back, or at the fourth hang with less than ten minutes between them, or the eleventh since the
Mac started, the kext switches video off until the Mac restarts. Jobs on that engine are over at once without reaching the
card, so nothing waits for them, and a program that asks for hardware video is told that there is none. Many of them go on
with the processor. The rest of the card keeps working.

It is on by itself and does nothing until Apple's driver reports a hang. `-vcnrecoveroff` in boot-args turns this off, and
what the next paragraphs describe with it.

The kext also keeps that hang from starting. On that day the video engine did not turn off when an encoder closed. Apple's
driver waited five seconds, gave up and left it marked as ready, and the next encoder sent its work to an engine that was
not listening. Now an engine that does not turn off in a second is turned off anyway and loaded again for the next
program, and a program only gets the engine when the engine said yes. Before an encoder opens, and when a player closes
under one, the kext also empties what players left in the decode queue, because Apple's driver can make the engine run
that old work again. `-vcnpoweroff` turns off only this part. The `VCNPower` property of `IOResources` counts what it did,
and `./doctor.sh` shows it.

It has not been tried on a real hang, because that would mean hanging a card on purpose. What was run is its code on a
made-up video engine with Apple's own driver functions, with that same hang: Apple's driver alone goes on for ever, and
with the kext it is over after the first reset. A real card may still do something else. If it happens to you, `./doctor.sh`
says how many hangs there were, when the last one was and how it ended; please send that.

## Low-latency H.264 for chosen apps (llrc)

Optional, from 1.5.0. Off unless you turn it on. macOS 14.8.9, 14.8.10, 15.8.2 to 15.8.5, 26.7.3, 26.7.4 (25G422, 25G429) and 26.7.5; only 26.7.3 was run on a GPU.

**What it does.** Chrome (WebRTC calls), Discord and WhatsApp ask macOS for a "low-latency" H.264 encoder. On this
setup (MacPro7,1 SMBIOS, RX 6800 XT) macOS refuses it (error -12902), so these apps encode the call's video on the
CPU (Chrome uses OpenH264). llrc does two things, only for the apps on its list:

- In every process of such an app, macOS ignores the low-latency request, so the app gets the GPU's normal hardware
  H.264 encoder.
- In the encoder process macOS starts for such an app, the GPU's video firmware gets the session's target bitrate
  and frame rate and runs its own constant-bitrate rate control. Without this the hardware encoder takes more than
  5 s to follow a lower target and sends too much at low bitrates, which hurts a call on a weak network.

Every other app (OBS, screen recording, FaceTime, AirPlay) keeps Apple's code, byte for byte. macOS starts one
encoder process (`VTEncoderXPCService`) for each process that encodes, and records which app it was started for (its
"responsible" process). The service checks that app's code signature against the list before it writes anything.

**Who it is for.** Video calls and streams in Chrome, Discord, WhatsApp or another Chromium or Electron app, on a
Navi 21 hackintosh with macOS 26.7.3.

**Turn it on or off.**

```
sudo ./install.sh --llrc                            # Chrome, Discord and WhatsApp
sudo ./install.sh --llrc=chrome,com.brave.Browser   # names (chrome, discord, whatsapp) or code-signing identifiers
sudo ./install.sh                                   # without --llrc: off again (--no-llrc says the same)
```

The list is kept as the service's arguments in its launchd plist; nothing else is stored. To find an app's
identifier: `codesign -dv "/Applications/Brave Browser.app" 2>&1 | grep '^Identifier'`. An identifier also covers
the app's helpers (`com.brave.Browser` covers `com.brave.Browser.helper.renderer`). The three names also check the
vendor's Team ID. An identifier you add yourself is matched by name only, so any program signed with that
identifier gets llrc, in its own process and in the encoder process that serves it.

Apps that are open when you turn it on are changed at once; the change applies to the next call or stream they
start. Turning it off or uninstalling does not undo it in apps that are open: the changes live in each process's
memory and are gone when the app quits.

**Check that it works.** `sudo ./doctor.sh` shows `llrc available ... for chrome, discord, whatsapp`, and while an
app on the list encodes:

```
encoder service pid 812 (for Google Chrome pid 790): preset speed; ...; llrc patched (chrome)
chrome pid 795 (Google Chrome Helper (Aperitif)): llrc client patched
```

In Chrome: open https://webrtc.github.io/samples/src/content/peerconnection/change-codecs/, pick a `video/H264` entry
whose `profile-level-id` starts with `4200`, `4d00` or `6400` (not `42e0`: Chrome always encodes that one in
software), press Start, and open `chrome://webrtc-internals` in another tab. The video `outbound-rtp` stats show
`encoderImplementation` `VideoToolbox` and `powerEfficientEncoder` `true`. Without llrc they show `OpenH264`.

**Measured** (RX 6800 XT, macOS 26.7.3).

- The same bytes in a test process (`tests/llrc_gpu_test.c inproc`), 720p30 noisy content, target 4 then 2 Mbit/s:
  2003 kbit/s in the second after the change, 2001 after that. Apple's rate control: 3583, then 2829. Through
  macOS's encoder processes, with two clients at once (`tests/llrc_e2e.sh`): the same numbers for the client on the
  list, Apple's numbers for the other one.
- Earlier, in a test process (same content): from 8 to 4 to 1 to 4 Mbit/s the firmware is within 10 % of each new
  target after 0.5 s (except 1 Mbit/s, see Limits); Apple's took more than 5 s. The largest frame is 1.19 times the
  average at 2 Mbit/s (2.61 before) and 1.24 at 4 Mbit/s (1.54). Latency is the same as Apple's hardware encoder
  (about 2.1 ms at 720p, 3.9 ms at 1080p). No decode errors and no GPU hang in more than 80 runs.
- Chrome 158, loopback WebRTC call in a separate test instance, 720p canvas source:
  - Fixed 1280x720: 29.3 fps, 4.7 ms per frame, Chrome at 38.9 % CPU (OpenH264: 19 fps, 15.7 ms, 56.6 %). Under a
    1 Mbit/s cap: 15.6 fps, no freeze (the client half alone: 13.8 fps, 1 freeze; OpenH264: 5.7 fps). Under
    300 kbit/s: 4 fps and 4 freezes (1.3 s). After the caps: 2412 of 2463 kbit/s (the client half alone: 1804).
  - Adaptive size: the GPU encoder at 640x360, on target (2393 of 2457 kbit/s under a 2.5 Mbit/s cap), no freezes,
    latency 26-27 ms (OpenH264: 29-37 ms). OpenH264 ran at 640x360 or 480x270; the client half alone at 1280x720.
    When WebRTC went below 640x360 (under the 1 Mbit/s and 300 kbit/s caps), Chrome switched to OpenH264.

**Limits.**

- macOS 14.8.9 (23J631), 14.8.10 (23J643), 15.8.2 (24H232), 15.8.3 (24H241), 15.8.4 (24H326), 15.8.5 (24H350), 26.7.3 (25G342), 26.7.4 (25G422, 25G429) and 26.7.5 (25G450). On any other build llrc stays off and `status` says why. Only 26.7.3 was run on a GPU; the other builds are checked in IDA and by the CPU test.
- Chrome always uses software (OpenH264) for constrained baseline H.264 (`profile-level-id` `42e0..`), and did so
  in these tests whenever WebRTC went below 640x360.
- Below about 1 Mbit/s at 720p the firmware reaches QP 51, the H.264 maximum, and sends more than the target (147 %
  at 1 Mbit/s on noisy content); the app then drops frames.
- On calm content at high bitrates the picture is a little worse than with Apple's rate control (PSNR 52.8 against
  59.6 dB at 1080p, 8 Mbit/s).
- Every hardware H.264 session of an app on the list gets this rate control, not only calls (a recording made in
  that app too). HEVC is not changed. Safari is not changed (it asks for another low-latency mode, which stays in
  software).
- The firmware gets the frame rate when the bitrate is set (in tests it followed the frames' timestamps, not
  `ExpectedFrameRate`). A change of frame rate alone takes effect at the next change of bitrate.
- An app started from a Terminal command counts as the Terminal: it gets the hardware encoder, but its encoder
  process keeps Apple's rate control. Start apps from the Dock, the Finder or with `open`.
- The encoder-process half stays until the app quits (the firmware keeps the rate control it was given until the
  session ends), also after `--no-llrc` or an uninstall.

**Not tested.** A call in Discord or WhatsApp (their files ask for the low-latency encoder and have a software
fallback; the installed service patched both apps while they ran, and their encoder processes, but no call was
made). A real camera, a real network or a remote peer. Other SMBIOS models and GPUs.

The installed service (root, through launchd) was run on one Mac (MacPro7,1 SMBIOS, RX 6800 XT, 26.7.3): Chrome 158,
loopback WebRTC at a fixed 1280x720, 29.1 fps, 2429 of 2500 kbit/s, no freeze. The other runs used a copy signed with
the debugger entitlement, as the user (`tests/llrc_e2e.sh` and the earlier Chrome runs).

## Hardware decode of wide HEVC (widedec)

Optional, from 1.5.6. Off unless you turn it on. macOS 15.8.2 to 15.8.5, 26.7.3, 26.7.4 (25G422, 25G429) and 26.7.5.

Apple's AMD driver accepts HEVC up to 4096 wide and 4320 high, and 8192 wide only for Apple's own internal apps. A 5K,
6K or 8K HEVC video is then decoded on the CPU. With widedec every app gets the 8192 limit, 8-bit and 10-bit 4:2:0, up
to 8192x4320. The height limit stays at 4320. H.264 is not changed: the driver stops at 4096x2304 there.

```
sudo ./install.sh --widedec      # on (add your other options)
sudo ./install.sh                # without --widedec: off again
```

It acts on the videos an app opens after the change. Turning it off does not undo it in a decoder process that is
already running: `sudo vcnencodefix unpatch <pid>` does, or closing the app.

**Tested on one card**, an RX 6800 XT on 26.7.4 (25G429): 24 pictures each of 4104x2304, 5120x2880, 6144x3456, 7680x4320
and 8192x4320, in 8 and 10 bits, all equal to FFmpeg's decode, with no GPU restart. The same clips (heavy noise, 3
reference pictures) decode at 48 pictures per second at 7680x4320 in 8 bits and 44 in 10 bits, so 8K at 30 plays and 8K
at 60 may not. Izzy opened hardware sessions at 5120x2880 and 7680x4320 on Sequoia. On the other builds in the list the
change was checked on the CPU against their driver, and no picture has been compared there: `tests/widedec_gpu.sh` in the
source does it on your card.

## How it works

- **VCNEncodeFloor.kext** is a Lilu plugin. Each encode session sends AMD's power manager one clock request when it
  starts, and that request has a field for a minimum video clock that Apple's driver leaves at zero. The kext fills
  it (1400 MHz video clock, 1225 MHz decode clock) for encoder requests only. The minimum ends with the session,
  so the card idles as before. It only hooks AMD's power library if the function it changes is the exact code it was made for.
  It also starts a hung video engine again, with two more functions of the driver under the same condition.
- **vcnencodefix** is a small root service (LaunchDaemon `com.droga.vcnencodefix`). For every `VTEncoderXPCService`
  process (where macOS runs hardware encoders) it changes a few instructions in that process's memory, the way a
  debugger sets a breakpoint. Files on disk, the system volume and other processes are never touched.
  - *preset*: the driver reads the preset from a field nobody sets; the read becomes the constant "speed".
  - *hevc10* (26.7.3 to 26.7.5 and 15.8.2 to 15.8.5; only 26.7.3 was run on a GPU): the AMD library told the video engine the input was 8-bit NV12 for a 10-bit session and never passed the chroma quantizer offset the stream header declares for 10 bits (Cr -3). The service changes those two places in the driver, together or not at all. 8-bit and H.264 sessions are unaffected.
  - *wide*: just before the statistics job is sent to the GPU, the work is split into more, smaller thread groups
    (for example 2 x 160 threads instead of 1 x 320 for 5120 wide). The total work is the same, and below 4097 pixels
    wide nothing changes at all.
  - *async* (HEVC; 26.7.3 to 26.7.5 and 15.8.2 to 15.8.5): Apple's HEVC plug-in hands each frame to its worker and then waits for that
    frame to be encoded before returning to the app, so the app prepares frame N+1 only after the GPU finished frame
    N. The patch moves that wait to the start of the next call, and to the flush and the end of the session, so the
    two overlap. Apple's own steps keep their order: each frame's statistics job and encode still run together, and
    frames reach the worker one at a time. The bitstream was byte-identical with and without the patch in every mode
    tried (3840x2160, 7680x4320, frame reordering, real time, Main10). The added code goes into a page the service
    allocates next to the plug-in.
  - *cc*: for every `ContinuityCaptureAgent` (started when an app opens an iPhone camera) and `avconferenced`
    (FaceTime's call daemon, always running), three changes in its copy of VideoProcessing. Both decode the other
    side's video through AVConference and VideoProcessing's VCPDec, and both put `DecoderUsage = 1` in the decoder
    specification, which sends AppleGVA down its FaceTime path that the AMD driver refuses. Apple's own code already
    removes that key right before the hardware decoder (and puts it back for the software retry), but only for
    other codecs on some board-ids; the patch makes that removal run for every codec. The same key sent later as a
    session property is dropped too, by Apple's own check for it. The third change is for the encoder: on the Mac
    Pro and iMac Pro board-ids VideoProcessing sends FaceTime's encoder (usage 42) to the T2 and tells FaceTime that
    H.264 is unsupported; the patch jumps over the two board-id compares of that check, so H.264 is offered and the
    encoder is a local VideoToolbox one (the GPU's when FaceTime asks for hardware). Apple's `BridgeEncode`
    preference, which also needs a real bridge device, still works. `AirPlayXPCHelper` (the AirPlay sender) gets the
    same changes: for an extended or mirrored display it asks for the same usage-42 encoder, which on those board-ids
    went to the T2 too (`err -18`, a black screen on the receiver); from Izzy's vcn-video-decoders. Not run with a real
    AirPlay receiver here. Every other process keeps Apple's code.

  - *llrc* (only with `--llrc`; 14.8.9, 14.8.10, 15.8.2 to 15.8.5 and 26.7.3 to 26.7.5): in each process of an app on its list, VideoToolbox and VideoProcessing
    ignore `EnableLowLatencyRateControl` (two short jumps), so the app gets the plain hardware encoder. In the
    `VTEncoderXPCService` started for such an app, AppleGVA's per-frame rate-control callback jumps to code in
    AppleGVA's unused header space that asks the driver for CBR with the session's bitrate and frame rate, and one
    entry of the driver's H.264 function table points to code in the driver's unused header space that fixes two
    stale fields and sends the rate-control setup again when the bitrate changes. That code is written first, then
    the table entry, then the jump. See [Low-latency H.264 for chosen apps](#low-latency-h264-for-chosen-apps-llrc).

  - *widedec* (only with `--widedec`; 15.8.2 to 15.8.5 and 26.7.3 to 26.7.5), for every `VTDecoderXPCService`, where macOS
    runs hardware decoders. The driver's capability check compares the width with 8192 when a flag for Apple's internal
    apps is set and with 4096 otherwise; the jump to the second comparison becomes a nop. Its height, area and minimum
    size checks stay. The driver also sizes the buffer of 10-bit reference pictures with a 32-bit product that overflows
    at 8192x4320 from 13 pictures up; the same four instructions in another order divide first and give the right
    number. That one is written before the width check and undone after it. From Izzy's vcn-video-decoders, except the
    buffer size.

  Before writing, it checks that the file is the validated build, that the bytes to change are exactly the expected
  ones, and that no thread is running them at that moment. For *async* no thread may be anywhere inside the
  encoder's frame, flush or teardown code, return addresses on each thread's stack included.

## Limitations

- Only the five macOS builds listed under Requirements (see there for what was run on a GPU). On another
  build the service stays off (`doctor.sh` says why); the kext works if AMD did not change the functions it uses.
- The restart of a hung video engine was never seen on a card. If AMD changes only the functions it uses, it stays off
  and the clock floor goes on.
- Tested here on one RX 6800 XT, and by testers on an RX 6900 XT. Other Navi 21 cards use the same driver code but
  were not tested.
- With NootRX, macOS loads AMDRadeonX6800HWLibs instead of AMDRadeonX6000HWLibs. The kext hooks both (the function
  it changes is the same code), but it was only run with AMDRadeonX6000HWLibs.
- `--encode-controls` (off by default; 26.7.4 and the other listed HEVC plug-in builds, run only on 26.7.4 25G429 with an RX 6800 XT) adds HEVC intra refresh through the AppleGVAHEVCEncoder plug-in. `vcnencodefix watch --encode-controls` patches its property setter and config serializer; a caller selects mode, offset and region with sentinel values of `AverageBitRate` whose top 16 bits are `0x5643`, and ordinary bitrate values pass through. QP map and temporal layers are not wired: the VCN 3 HEVC data processor has no rate-control QP-map entry and there is no temporal-layer path in the plug-in or driver.
- Power use while encoding was not measured; the clock floor keeps the video engine at full speed during an encode
  session, and only then.
- The quality cost of the `speed` preset was not measured.
- The HEVC encoder plug-in is loaded when an app creates its first HEVC session. The service finds a new encoder
  process within about 10 ms of its start and patches the plug-in within about 10 ms of it loading; OBS sends its
  first frame about 260 ms after the start (measured with 1.0.1 in OBS: patched 148 ms after the start). If a frame wider than 4096 is sent before the patch, that frame stalls
  the GPU for a few seconds (version 1.0.0 looked for new processes only every 250 ms and lost that race in OBS at
  5120x2160).
- llrc: macOS 14.8.9, 14.8.10, 15.8.2 to 15.8.5 and 26.7.3 to 26.7.5, off by default; only 26.7.3 was run on a GPU. Its own limits are listed in
  [its section](#low-latency-h264-for-chosen-apps-llrc).
- cc knows the VideoProcessing of macOS 15.8.2/15.8.3 (the same file), 15.8.4/15.8.5 (the same file), 26.7.2/26.7.3 and 26.7.4/26.7.5 (25G429 and 25G450); elsewhere it stays off and `status` says
  why. The decoder part was run with a real iPhone camera on an RX 6900 XT (15.8.2): `Created HW video decoder`, HEVC
  1920x1088 decoded in 5 to 9 ms a frame. The encoder part was run on its exact code in a test process on a
  MacPro7,1 SMBIOS (26.7.3, RX 6800 XT, `tests/ftenc_test.c`): before, H.264 reported unsupported and the session
  failed with -18; after, H.264 supported and the session, with hardware required, encoded 30 frames. No FaceTime
  call was tested. A process already running when the service starts is patched then, and the fix applies to the
  next decoder or encoder it creates (the next call, or stop and start the camera).
- async knows the HEVC plug-in of 26.7.3 to 26.7.5 (identical code) and the one of 15.8.2 to 15.8.5, whose
  code is the same apart from addresses; only 26.7.3 was run. Elsewhere it stays off and `status` says why. `--no-async` or stopping the service does not remove it from an encoder process that
  already has it, because removing it with a frame in flight would race with Apple's code: it lasts until that
  process exits. It was run with vtenc and OBS only; other apps (Final Cut Pro, Compressor, HandBrake, FaceTime)
  were not tried.
- HEVC Main only unless `-vcnhevc10` is set and the `hevc10` service fix applies (26.7.3 to 26.7.5 and 15.8.2 to 15.8.5; measured on 26.7.3 only, PSNR Y 47.0, U 43.7, V 46.1 dB). Sizes accepted by macOS are unchanged.
- The wide fix was checked by running its exact code on the CPU for every width up to 16384 (arguments identical
  to the original up to 4096 wide, the same total work above), and on the GPU at 5120x2160 only. Other widths above
  4096 were not encoded, and whether rate control behaves exactly as below 4096 was not checked.

## Troubleshooting

- `install.sh` says neither patch applies: your macOS build is not one of the supported ones, or there is no AMD
  driver.
- `VCNEncodeFloor: not loaded` after a reboot: check that OpenCore boots from the EFI you changed (its
  `EFI/OC/config.plist` must have the entry: `bin/vcnencodefix efi-check /Volumes/EFI/EFI/OC/config.plist`), that Lilu
  is loaded, and that `-vcnflooroff` is not in your boot-args. On macOS 14 or 15, an entry written by 1.2.0 or
  earlier has `MinKernel` 25.0.0 (Tahoe only) and OpenCore skips the kext: `efi-check` says "old entry", and
  `sudo ./install.sh --efi /Volumes/EFI` from 1.2.1 or later changes it to 23.0.0.
- `off: Apple's AMD driver changed and this version does not know the new one`: this macOS build changed the function
  the kext uses, named after that sentence; it stays off. Versions before 1.5.7 say `build not validated`.
- `off: another plug-in is using the same part of Apple's AMD driver`: some other Lilu plug-in took the function named
  after that sentence in a way that cannot be shared. Without that plug-in the kext works again.
- `waiting for AMDRadeonX6000HWLibs or AMDRadeonX6800HWLibs` stays after boot: neither Navi 21 power library loaded,
  so the GPU is not a Navi 21 driven by macOS's AMD driver.
- The service log is full of `task_for_pid failed ((os/kern) failure)` and nothing gets patched: SIP's Debugging
  Restrictions are on (see Requirements). From 1.2.2 the line ends with ": SIP Debugging Restrictions are on" and
  `./doctor.sh` shows `access REFUSED`.
- The service log is `/var/log/vcnencodefix.log` (rotated at 1 MB).

When reporting a problem, include the report file `./test.sh` writes, or the output of `sudo ./doctor.sh`.
## Building from source

`./build.sh` builds the kext, the service and the test encoder, runs the tests and writes
`dist/VCNEncodeFix-<version>.zip`. It needs the Command Line Tools and the pinned kext SDK and OpenCore sample
config that `tools/bootstrap.sh` (at the top of the repository) fetches into `deps/`. See `docs/building.md`.
