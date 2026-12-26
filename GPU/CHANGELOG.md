# Changelog

## GPU sensors 0.10.3

When the driver keeps sending a power limit above the one held with an undervolt, the undervolt stays now. 0.10.2 answered three times and then took both back, so the program lost what it had asked for. Nobody has seen a driver do that, and giving up was not what the program wanted. The kext now sends the held limit four times a second for as long as the driver goes on, and before any new change of the program. That is no load for the card and no endless loop.

Tested against the model of the card, not on a card.

## Decoders 0.3.18 and loader 1.1.7: damaged HEVC files

The HEVC reader refuses more of what the standard forbids. Before, a damaged file could make it read two bytes past its own memory or work with numbers that no real film has. The readers of all seven formats were fed thousands of damaged copies of small films, under the compiler's memory checks.

Uninstalling the GPU sensors leaves `/Library/PrivilegedHelperTools` alone, also when nothing is left in it. That folder belongs to macOS.

The decoders changed, so the loader kext has to be installed with them.

## Decoders 0.3.17, loader 1.1.6 and encoding fix 1.5.9: macOS 15.8.4, 15.8.5, 14.8.10 and 26.7.5

The package knows macOS 15.8.4 (24H326), 15.8.5 (24H350), 14.8.10 (23J643) and 26.7.5 (25G450). They were read from Apple's update files and nobody has run them on a card yet, so the lists say so.

The video driver of 15.8.4 and 15.8.5 is one file with the same code as in 15.8.3. The decoders accept drivers by name and refused it, so AV1 and VP9 would have gone back to the processor after that update. The drivers of 14.8.10 and 26.7.5 are the files of 14.8.9 and 26.7.4. As on 14.8.9, only the encoding fix works on 14.8.10.

The decoders changed, so the loader kext has to be installed with them: 1.1.5 does not know them and macOS would keep them out of Safari. VCNJpeg and the sensors do not change. VCNJpeg compares the driver's code by itself and the sensors look at the start of one function; both are the same in the four new versions.

The encoding fix keeps its own history in `encode/CHANGELOG.md`.

## Encoding fix 1.5.8

The encoding fix's kext keeps the video engine of a Radeon from being handed to a program when it is not listening, which is how the hang of 2026-12-23 began. An engine that does not turn off when its last program closes is turned off anyway and loaded again for the next one, and a program that cannot have it is told so. `-vcnpoweroff` in boot-args leaves this part to Apple's driver. It has not run on a card yet; `encode/CHANGELOG.md` has the details.

## Encoding fix 1.5.7, VCNJpeg 1.0.4 and loader 1.1.5

A video job that hangs the card no longer takes the desktop with it. On an RX 6800 XT, on 2026-12-23, one encoder job hung and Apple's driver sent it again 51 times in six minutes, until macOS restarted the Mac. The driver marks the job as empty before sending it again, and its video part throws an empty job away without saying that it is done. The encoding fix's kext now says so, starts the video engine again with the other programs' work, and if the engine keeps hanging or does not come back it switches video off until the next restart, while the rest of the card goes on. It is on by default and `-vcnrecoveroff` turns it off. It was checked with Apple's own driver functions on a made-up card, with that same hang, and never on a real one. If your video engine hangs, `encode/doctor.sh` tells what happened, and I would like to see it.

The encoding fix and VCNJpeg no longer keep a list of macOS builds. They compare the driver functions they use with the ones that were read, so an update that does not change them needs nothing from you. When one changed, the kext stays off and its state says which. The loader still has its list, now with the plug-ins of every release since 1.88.0.

VCNJpeg stops the JPEG block before the Mac sleeps, takes no work until the card is back and starts it clean. One picture that times out no longer turns hardware JPEG off until the restart: the block is reset and goes on, up to a limit. It also keeps 48 MB of the Mac's memory and not 128, which holds 4:2:2 video up to 5760x2880. Bigger video goes to Apple's software decoder unless you add `vcnjpegpool=96` to boot-args, as `jpeg/README.md` explains.

The encoding fix keeps its own history in `encode/CHANGELOG.md`.

## Installer

An install no longer puts an older part over a newer one. It used to replace whatever was not the same build, so a package with VCNEncodeFloor 1.5.5 would have taken 1.5.7 off the EFI, and the window offered that as an update. Now the kexts on the EFI, the encoding service, the decoder plug-ins and the Resolve library stay when their version is higher, the checks and the window call them newer than the package, and a kext that stays still gets its `config.plist` entry repaired. `--allow-older` in the Terminal goes back on purpose.

## GPU sensors 0.10.2

The driver can send a power limit of its own at any moment: macOS changes the power of the GPU, the driver starts again, another program uses the same call. If that limit was above the one held together with an undervolt, the undervolt kept running with the extra power and the kext only wrote the number down. Now it answers within a few milliseconds and sends the held limit again. If the driver insists, more than three times with less than a minute in between, the kext gives in and takes back the undervolt and the limit, and the program has to ask again. Two programs that overrule each other would never stop, and the undervolt is the part that needs the limit.

A lower limit from the driver is left alone, because that can be macOS cooling the card. That also holds when the lower one arrives while the kext still waits to answer a higher one. The kext also remembers it: while the driver wants less than what a program holds, the driver's number is the one that goes to the card, after a new fan curve or undervolt, on a retry, when a program asks for a new limit and on the way back. Once the driver asks for more again, the held limit counts again. A sleep or a new start of the driver clears what it remembers. When the power source changes, the driver sends the limit the card already has once more; that is the kext's own number and not a wish of the driver, so it does not count.

There is one case the kext cannot read. When the driver asks for its normal limit, that can mean "as usual" or "not the raised one any more". It takes the cooler meaning, so a raised limit does not come back by itself after that; asking for it again does it.

One read of the fan and clock settings that failed used to close them until the next sleep or restart: the kext took "no data right now" for "not available on this card". Now the next request simply reads again.

Tested against the model of the card, not on a card.

## GPU sensors 0.10.1

An undervolt held together with a lower power limit no longer gets more power than that limit. The two behave differently over a sleep: the driver wakes up with its own limit and the undervolt still on the card, and nothing may be sent to it for the first seconds. So with 0.10.0 the undervolt could run at full power for about 5 s after a wake, longer if a call failed. Now both go back to stock before the Mac sleeps, in the moment macOS announces the sleep, and the program asks for them again after the wake as it always did. Every other hold works over a sleep as before.

If the card refuses to take the undervolt back, the lower limit now stays with it. 0.10.0 put the full limit back all the same and then turned changes off, which was the wrong way round. A restart clears both, and `NotBack` names both. After a sleep, or if the driver starts its power management again, the kext sends that lower limit first, as soon as the card may be talked to.

The rule behind it is one order in every path: the lower limit goes on before the undervolt and comes off only once the card was read back at stock. The card model used by the tests now watches that at every change, on two cards with different limits. It was not run on a card. An app that does not know 0.10.1 says the GPU package is out of date and leaves GPU control off; the readings go on.

## GPU sensors 0.10.0

One program can now hold a power limit and a fan, clock or voltage change at the same time. Until 0.9.6 the second of the two got "busy", so anyone who keeps an undervolt all day could not move the power limit. The kext keeps one record of what is held, and whatever ends it (the program quits or dies, 30 s of silence, a sleep, the watchdog, a call that fails or reads back wrong) takes back all of it, a raised limit first and a lowered one last. `gpucontrol hold power 230 volt 1050 -- <command>` asks for both. The ranges are the same as before.

Writing the test for that turned up four older faults, all fixed. One error answer while the fan curve or the undervolt went back left it on the card until the next restart; now it is tried again, as the README always said. When writing went off for another reason, only the fan and clocks were put back and a changed limit stayed. If the driver started its power management again, the kext kept sending to the old object and never noticed that the card had lost what it held. And at power off a way back that was still running was cut short; it now gets 1 s to finish.

`WriteState` has a new number, `NotBack`, that names what could not be put back when writing went off. `VersionInfo` reads `REL-0100-` and the date. RyzenStatus only sends values to kexts it knows, so an older app says the GPU package is out of date and leaves GPU control off with this kext; the readings go on. The app still holds one kind at a time.

The faults and both kinds at once were tested against a model of the card, not on a card. On an RX 6800 XT with macOS 26.7.4 the kext gives its readings, holds the app's undervolt and gives it back at a sleep.

## Decoders 0.3.16, loader 1.1.4 and GPU sensors 0.9.6

The MPEG-2, VC-1 and MPEG-4 decoders accept the video driver of macOS 15.8.2 (24H232) and 15.8.3 (24H241), which is one binary. It was compared in IDA with the driver of 26.7.3, where the three codecs ran on a GPU: 288 of its 318 decode functions are identical, and the changed ones these decoders go through read the same offsets and write the same values. The feedback buffer, the message sizes, the ring command, the virtual tables and the video engine firmware are the same, so nothing is handled per build. The earlier note that both versions differ on the decode path was true of 14.8.9 only, which stays off. Both builds are listed as `untested-on-gpu`: wh0ami7 reports the three codecs decoding in hardware on an RX 6900 XT with 15.8.3, with his own build, and this one has not run there. AV1 and VP9 did not change. The loader 1.1.4 lists the new plug-ins.

GPU sensors 0.9.6 takes `gpuprofile=1` (3D full screen) and `gpuprofile=4` (video) next to 0, 2 and 16. In Apple's library the setting goes to the power firmware one bit up, which gives the bits Linux uses for the same two presets, in 15.8.2, 15.8.3, 26.7.3 and 26.7.4. VR (8), custom (32) and mixes of bits are still refused. A bare `gpuprofile` with no value reads as 1, because that is how the kernel counts an argument without one. A test kext set 4 on an RX 6800 XT on 2026-11-06: the firmware got its video bit, with no GPU reset and no measurable gain in decoding. 1 has not run here, and neither has been set here with `gpuprofile`. The app names both in its 14 languages.

GPU sensors 0.9.6 also asks the driver for all its readings on Navi 23 (RX 6600, 6600 XT, 6650 XT), not only on Navi 21. Until now those cards only got the 12 values of the driver's own list; this adds the memory and regulator temperatures, the SOC and memory voltages, the throttler status and the SOC, video and fabric clocks. Apple's library fills them at the same places for both chips in 15.8.2, 15.8.3, 26.7.3 and 26.7.4, from a table it copies from the power firmware every second anyway, so nothing new is sent to the card. Two things that would have been false readings are not published: the clocks of a second video engine, which Navi 23 does not have, and a voltage of 1550 mV or more, which is what the driver makes of a rail its regulator says nothing about. Navi 22 stays out, and `sensors/README.md` says why. `install/sensors.sh` takes those cards too. This was read in the driver and has not run on a Navi 23.

The decoders on 15.8, the two profiles and the sensors on Navi 23 come from wh0ami7's pull request #226.

## Decoders 0.3.15, loader 1.1.3, encoding fix 1.5.5, GPU sensors 0.9.5 and VCNJpeg 1.0.3

The video decoders 0.3.15 attach Dolby Vision RPU and HDR10+ metadata in AV1 and CleanAperture and pixel aspect ratio in AV1 and VP9 to each shown picture, and clear them when `PropagatePerFrameHDRDisplayMetadata` is false. The libaom and libvpx test vectors pass at 242 of 244 AV1 and 304 of 318 VP9 bit-exact, with 2 AV1 and 13 VP9 streams refused and one more VP9 stream, damaged on purpose, failing as expected. The loader kext 1.1.3 lists the new plug-in builds.

The encoding fix 1.5.5 no longer lists every process 100 times per second: the service sleeps until a program starts (1.83 s of CPU in 30 s before, 0.11 s after). Since 1.5.4 it has an off-by-default `--encode-controls` switch for HEVC intra refresh, using sentinel values on the public `AverageBitRate` property; QP map and temporal layers have no HEVC path and the private keys still return -12900. It also adds the optional `clock-floor` command with selector 258, covered by mock-transport unit tests only. On an RX 6800 XT with macOS 26.7.4 (25G429), 300 frames at 1080p had one IDR and no later IDR, and the switch-off output was byte-identical to the unpatched encoder. The low-latency H.264 table covers all six stable builds.

GPU sensors 0.9.5 reads Polaris, Vega, Radeon VII and RX 5000 cards from PerformanceStatistics without GPUSensors.kext, keeps a start-up power window and ceiling per card, and rejects a MorePowerTool table outside it unless `-gpumpt` is set. Writes stay only on the RX 6800 XT and RX 6900 XT. VCNJpeg 1.0.3 knows five macOS builds; AMD kexts 3.46.1 read every Nuvoton NCT67xx chip and are packaged with these parts.

The video prototypes in `GPU/extras/videotools` add HEVC with alpha and MV-HEVC stereo from ordinary VCN HEVC streams, and a GPU float DIS-like optical flow and interpolation engine on Metal with a C twin. Thanks to Izzy for the ideas and the reference work.

## Decoders 0.3.14 and loader 1.1.2: AV1 and VP9 pass the libaom and libvpx test vectors

The decoders were run against the official test vectors of libaom and libvpx, 244 AV1 and 318
VP9 streams, each frame compared with the MD5 list the project publishes next to it. On an
RX 6800 XT with Tahoe 26.7.4 (25G429), 0.3.13 got 237 AV1 and 285 VP9 streams bit-exact. The
streams it got wrong came from three things in the message Apple's driver builds for the video
engine, and 0.3.14 fixes all three.

AV1 with 3, 5, 6 or 7 tile columns or rows. The driver writes the tile counts as a power of two
(1 << TileColsLog2), so the engine was told 4 columns when there were 3 and left the last
superblock of the last tile black on every frame. Any video with such a layout hits it, 720p
with seven columns for example. The AV1 session now puts the real counts in the message, as
Mesa does on Linux.

AV1 with spatial layers, where a 1280x720 frame predicts from a 640x360 one. The driver sized
the reference pictures for each frame, so the first larger frame got a new, empty set of
references and predicted from black. The references are now laid out for the largest frame the
sequence header allows, again as Mesa does.

VP9 streams that start small and grow. The engine keeps the reference layout of the first
message of a session, and the message gave each frame's size, so every inter frame after the
stream grew came out wrong. The message now always gives the session's size.

Each of these fixes only touches a message that holds exactly what the driver is known to write
there; anything else is left as the driver built it. With 0.3.14, AV1 is 242 of 244 bit-exact
(the two monochrome streams are refused and play in software) and VP9 304 of 318 (13 streams
the engine cannot do are refused, and one stream is damaged on purpose). 26.7.4 (25G429) is now
marked as tested on a GPU for AV1 and VP9 in `install/validated-builds.json`.

`tools/diag/fetch_vectors.sh` downloads the same 562 vectors from the two projects' own buckets
and checks each against `tools/diag/vectors-sha256.txt`; `tools/diag/decode.py --extra` reads
their MD5 lists, and counts a stream the decoder declines when the session is made as refused,
not failed. `vtvp9test` reads libvpx's MD5 lists and decodes a file that ends inside a block up
to its last complete one. The loader is 1.1.2 because it lists the new plug-ins.

## Kexts 3.46.1, GPU sensors 0.9.5, VCNJpeg 1.0.3 and encoding fix 1.5.2

Nothing in this entry was installed, loaded or run on a GPU. The checks are host tests, comparisons in IDA against the extracted kernel collections and code builds from this source.

AMD kexts 3.46.1 read every Nuvoton NCT67xx chip that Linux nct6775 lists: the chip ID is read with its mask, fan mode comes from bits 7:4, the channel 7 check is kept, and the fan and voltage tables follow Linux. The GPU control command shows `(raised)` or `(lowered)` when the held power limit differs from the start-up one. Selector 96 checks the fan number before narrowing it. With several AMD GPUs, the fan curves follow the card that drives the display or has the fan sensors, never a Navi 24, an unsupported card, or a Navi 22 that drives no display.

GPU sensors 0.9.5 keeps a start-up power window and an absolute ceiling per card, from the RX 6800 to Navi 23, and rejects a MorePowerTool table outside the window unless the Mac boots with `-gpumpt`. It reads the RX 6800 (73BF rev C3), RX 6900 XT XTXH (73AF), RX 6950 XT (73A5) and Navi 23 (73E0-73EF, 73FF) read-only, with the reason in the app. Writes stay open only on the RX 6800 XT and RX 6900 XT (73BF rev C0 and C1), where the write path was already proven. In IDA the write functions start the same in both libraries, but `set_power_limit`, `set_od_table` and `write_smc_table` use `+0x3f0` / `+0x3d0` in `AMDRadeonX6000HWLibs` and `+0x380` / `+0x360` in `AMDRadeonX6800HWLibs`; 14.8.9 has no local symbols for those functions. Those cards and builds stay read-only.

VCNJpeg 1.0.3 knows 14.8.9 (23J631), 15.8.2 (24H232), 15.8.3 (24H241), 26.7.3 (25G342) and 26.7.4 (25G422, 25G429). The 14.8.9 library is stripped, so its table uses offsets checked in IDA and the kext hooks by address. The other builds keep the code and offsets of 26.7.3. Only 26.7.3 ran on a GPU; the other builds are `untested-on-gpu`.

Encoding fix 1.5.2 extends the low-latency H.264 table to all six builds with their own byte patterns and addresses, checked in IDA and in `llrc_test` on the CPU. Only 26.7.3 ran on a GPU. Decoders stay at 0.3.13; the legacy MPEG-2, VC-1 and MPEG-4 decoders stay off on 14.8.9, 15.8.2 and 15.8.3 because their decode paths differ from 26.7.4.

## Decoders 0.3.13, loader 1.1.1, VCNJpeg 1.0.2 and encoding fix 1.5.1: macOS 26.7.4 final (25G429)

Checked from the installer before updating (its cryptex rebuilt with `rawpatch`, the kernel
collections read from the payload); nothing here ran on a card on 26.7.4 yet.

- Decoders: `AMDRadeonVADriver2` of 25G429 has a new UUID, `888CDD0AD9483FA094F446D6B4CB01CA`,
  with all 2760 functions identical to 25G422 and 26.7.3. It is added to `kValidatedDrivers`
  in `decode/av1/vcnav1.c`, `decode/vp9/vcnvp9.c` and `decode/common/vcnlegacy.c`, and 25G429
  to `install/validated-builds.json` with `av1`, `vp9`, `legacy` and `jpeg` set to
  `"untested-on-gpu"`.
- VCNJpeg 1.0.2 knows more than one build. `jpeg/kext/hwlibs_expect.hpp` now holds a table:
  one entry per `AMDRadeonX6000HWLibs` and one per `AMDRadeonX6000`, which names the HWLibs
  entry of its own build. The kext picks both by LC_UUID and stays off when they come from
  different builds. The table has 26.7.3 (25G342) and 26.7.4 (25G429): 25G429's HWLibs has
  all 11923 symbols at the same offsets with the same code as 26.7.3's, so the offsets of
  `jpeg_layout.hpp` hold, and its two `AMDRadeonX6000` functions are the same code (the video
  context's moved by 12 bytes). `jpeg/tools/gen_expect.py` takes several builds, from a KDK or
  from the system kernel collection; `install/check_lists.sh` and the test against this Mac's
  driver in `tests/run.sh` read the table's builds.

## Decoders 0.3.12: one stuck video command turns hardware decoding off for the process (host tests only)

- A tester's RX 6600 (Tahoe 26.7.3, a Chromium browser) froze: one video decode command never
  finished, macOS restarted the GPU four times in a minute, then the Mac froze. Apple's driver
  recovers a hung video engine by resetting only its queue; when that reset fails it refuses
  every later submission and whoever waits on the GPU waits forever (read in IDA, 25G342). The
  danger is the next submission: the browser closes the broken decoder and opens a new one for
  the next video, or for AV1 after VP9.
- Now, when a decode command does not finish in time and no system sleep explains it, hardware
  decoding stops for the whole process, in every VCN decoder it has loaded (AV1, VP9, MPEG-2,
  VC-1, MPEG-4): a new decoder is refused as "not available" before the driver is touched, and
  decoders already open fail their next frame as a malfunction, so the browser or app goes on
  with its software decoder. It stays off until the process quits (quitting the browser turns
  it back on); no timer, no retry. Each decoder says so once in its own log subsystem.
- After the trip, no session of the process sends the engine anything more, its close included:
  the stuck session and every other one close on a background thread without the driver's own
  teardown (DeleteContexts and DeleteDriver send the engine a command and wait for it with no
  limit), as a session from before a sleep does. What that leaves allocated is returned when
  the process quits.
- The plug-in bundles are separate images, each with its own copy of the shared code. They
  share the state through the process's local notification center, which the sleep code
  already uses to count each other's sessions; a decoder loaded after the trip asks once and
  finds it.
- A command that times out because the Mac slept during it still rebuilds the session, as in
  0.3.8. A failed status query or a driver error code still stops only that session.
- `tests/sessiontest.c` (both codecs, made-up driver): what trips it and what does not, an open
  session refused without a command, a new one refused before the driver is loaded, and both
  closed after the trip without a driver call; `tests/mutants.sh` adds a damaged build that
  still tears down after a trip.
  `tests/staletest.c` now loads three copies of the session code: a trip in one stops new
  sessions in the others, also in one loaded after the trip. The Motion JPEG decoder goes
  through the VCNJpeg kext, not this wait, and is unchanged.

## Two OpenCore EFI partitions: the right one is found without --efi

- When more than one EFI partition holds OpenCore and OpenCore does not say which one it
  started from (no bit `0x1` in `ExposeSensitiveData`), the installers that put a kext on
  the EFI (sensors, loader, encoder, the window's Install) no longer stop and ask for
  `--efi`. They compare each copy's `Kernel > Add` with the kexts this Mac is running: the
  copy with the same versions is the one it started from, and an old copy on another disk
  (older Lilu, WhateverGreen...) loses. Identical copies: the one on the disk macOS runs from,
  stated as a guess with the other partition named. Only when even that cannot tell does it
  stop as before. Reported by a tester with OpenCore on two disks.
- `install/resolve.sh check`: on a Resolve other than 21.2 the message now says the library
  was made for 21.2 and to update Resolve, instead of "not one the library knows".
- `tests/efi_tiebreak.sh`: made-up EFI folders (same and older versions, codeless, disabled,
  not running and out-of-range kexts, identical copies), in `tests/run.sh`.

## Decoder check: a warning when NootRX is loaded

- `install/decoders.sh check` (and the app's decoder window) warns when NootRX is loaded.
  NootRX loads GPU firmware of its own (SMU, PSP, VCN) in place of Apple's, and the decoders
  were only ever tested with Apple's. A video-engine freeze reported on an RX 6600 with NootRX
  (Tahoe 26.7.3, YouTube in a Chromium browser) did not come back on an RX 6800 XT with Apple's
  firmware: the same two videos in Chrome and Comet, 46 switches, no GPU reset.
- When Apple's driver supports the card by itself (its device ID is in the `IOPCIMatch` lists
  of `AMDRadeonX6000.kext` on disk, read at check time), the warning says NootRX is not needed
  there and to try WhateverGreen if videos freeze the Mac. Nothing is blocked.
- `tests/nootrx_warning.sh`: six made-up Macs (native and non-native cards, no NootRX, an
  unreadable driver plist), in `tests/run.sh`.

## Decoders 0.3.11 and VCNJpeg 1.0.1: fixes from Izzy (host tests only)

From Izzy's vcn-video-decoders (c1d32438), ported to this tree.

- AV1: a frame that shows, sizes itself from, or takes its primary reference from an empty
  reference slot is refused (`missing_ref`, reported as a missing reference) instead of being
  sent to the GPU with nothing in that slot.
- AV1 and VP9: when the list of pictures kept across a rebuild after a sleep cannot be
  allocated, the pictures are put back and the frame fails, instead of losing them
  (`common/vcnkeep.h`, `tests/keeptest.c`).
- VCNJpeg: giving the power client back with no accelerator found now clears the flag, so a
  later request can run again; before, it stayed set for good (`jpeg/tests/power_test.cpp`).

## Decoders 0.3.10: Firefox shows the picture

- Firefox played the sound of a video our decoders took and showed a black picture. Firefox
  draws in another process: it sends each decoded frame there by IOSurface ID, and that process
  opens it with `IOSurfaceLookup`, which only finds surfaces made with `kIOSurfaceIsGlobal`.
  Firefox asks for that flag in its session's destination attributes, but the decoders fill
  buffers from pools of their own and never carried it over.
- Every decoder (AV1, VP9, MPEG-2, VC-1, MPEG-4 and Motion JPEG) now reads the destination
  attributes when a session starts (`VTDecoderSessionGetDestinationPixelBufferAttributes`) and
  makes global surfaces only when the client asked for them (`common/vtglobal.h`). Safari and
  Chrome pass surfaces by Mach port and do not ask, so theirs stay private, as before.
- Checked on the RX 6800 XT with AV1, two processes: with Firefox's attributes another process
  finds all three surfaces it looks up (none on 0.3.9); without them it finds none, as before.
  300 frames, 0 errors, same speed.
## GPU sensors 0.9.4: GPU control on the RX 6900 XT (host tests only, not run on a 6900 XT)

- **The RX 6900 XT (73BF rev C0) may now be written, not only read.** Since 0.8.0 the kext
  read it exactly like the RX 6800 XT (routes, start-up limit, OD8 table, stock values, power
  range) but never opened writing on it (`WriteOff` 15, `ReadOnlyCard`), so RyzenStatus showed
  "This card can only be read". Every limit the control keeps comes from the card itself (the
  start-up power limit, the OD8 range from escape 0x9f, the stock fan curve and clocks), so
  `deviceAllowed` now takes revision C0 as well as C1, and the same checks apply. A tester's
  RX 6900 XT reads through it (RyzenStatus page, 2026-12-05): start-up 289 W, power range
  260-289 W, and the fan curve preview said the kext would accept it. No write has been run on an
  RX 6900 XT yet.
- `ReadOnlyCard` and its paths stay, for a card added to the readable list before its
  writes are allowed; no card reaches it now. Its text no longer names a card: "this card can
  only be read: writing never opens on it".
- The app accepts GPUSensors 0.9.4 (`checkedReleases` gains "094"; `shippedRelease` is
  "094"). The channel and the curve checks are unchanged from 0.9.3.
- `controltest`: C0 is allowed, and no readable revision is left read-only.

## DaVinci Resolve 1.0.0: VP9 in WebM and Matroska on the GPU (checked on Tahoe 26.7.3)

- **New part, `resolve/` and `install/resolve.sh`.** DaVinci Resolve decoded VP9 in MP4
  with the GPU, but VP9 in `.webm` and `.mkv` with its own software decoder. Its VP9
  decoder choice wants a VP9 configuration record (`vpcC`), which WebM and Matroska files
  do not carry. Without it, Resolve also leaves the clip's chroma format and bit depth at 0,
  so its VideoToolbox decoder refuses the clip. `vcnresolve.dylib`, loaded into Resolve at
  start, replaces that choice. For such a clip it reads the profile and bit depth from the
  first frame of the open file, and gives them to the decoder only while the decoder is
  made. AV1, HEVC and H.264 in Matroska already went to the GPU, and they are unchanged.
- The library changes nothing in a Resolve whose code it does not find byte for byte
  (`resolve/patterns.h`). It leaves 4:2:2, 4:4:4 and 12-bit VP9 to Resolve.
- `install/resolve.sh install` copies the library and adds one weak load command for it to
  the Intel part of Resolve's executable, then signs Resolve again (ad hoc, as it is
  signed now). `uninstall` undoes both. `check` (also in `install/check.sh` when Resolve is
  installed) says whether it is installed and whether this Resolve is a known version.
- Checked with Resolve Studio 21.2.0 build 6 on an RX 6800 XT. An 8-bit 4K VP9 WebM and a
  10-bit profile 2 WebM open `VP9VCNDecoder` sessions, and Resolve asks for 8-bit (`420v`)
  and 10-bit (`x420`) pictures respectively. The WebM render is identical, bit for bit, to
  the MP4 render of the same stream. The 10-bit render matches Resolve's own software decode
  of the same file to within 3 codes in 1023.

## Decoder installer: apps that also encode (checked on Tahoe 26.7.3 with DaVinci Resolve)

- **Apps that look at the encoders before they decode lost every decoder of ours.** CoreMedia
  reads each plug-in folder once per process and keeps the rules of the first reader.
  VideoToolbox's encoder side reads `/System/Library/Video/Plug-Ins` demanding Apple's
  signature, so once an app had listed the encoders or opened a compression session, the
  decoder side got the same folder with that rule and dropped AV1, VP9, MPEG-2, MPEG-4, VC-1
  and JPEG for the life of the app. DaVinci Resolve does this at launch and decoded AV1 with
  its own software decoder. Sequoia 15 has the same code in VideoToolbox and CoreMedia.
  Sonoma 14 demands Apple's signature in every decoder folder, so the decoders do not load
  there at all; the installer already refuses it.
- `decoders.sh install` now also puts one link per plug-in in
  `/System/Volumes/macOS/System/Library/Video/Plug-Ins`, a folder VideoToolbox's decoder side
  reads without a signature check and its encoder side never reads. VideoToolbox lists each
  plug-in once when both folders lead to it. The folders on the way are made when missing;
  if one holds anything that is not ours, the links are left out and the install says so.
  `uninstall` removes the links and the empty folders; `repair` puts them back with the
  plug-ins.
- `decoders.sh check` reports plug-ins of ours running without their links ("Decoders in
  apps that also encode", a warning) and calls such an install outdated, so the app offers
  the update. `check.sh` lists a link whose plug-in is gone as a leftover.
- Checked on Tahoe 26.7.3 (25G342) after the install and a reboot: a process that lists the
  encoders or opens an HEVC compression session first still gets AV1, MPEG-2 and JPEG by
  hardware (before: AV1 refused), and DaVinci Resolve Studio 21.2 renders a 3840x2160 AV1
  clip with `com.droga.vtav1vcn` (no firmware errors) instead of its software decoder.
  Sequoia 15 is not checked on a machine; its VideoToolbox and CoreMedia were read only.

## GPU loader (VCNVTLoader 1.1.0, list only)

- `decode/loader/released-builds.txt` also lists the AV1 and VP9 plug-ins of Izzy's vcn-video-decoders releases 1.1.2
  and 1.1.3 (as his repository's list does), so this loader keeps accepting them on a Mac that moves from his release
  to the RyzenStatus package before the plug-ins are replaced. The kext's code and version are unchanged; its list of
  allowed hashes grows by four.

## Decoder installer: boot snapshot safety (not released; tested with stand-ins only, not on a real system volume)

Ported from Izzy's vcn-video-decoders installer (8d7d6aff, 56233e4d and 7ad9643a on
`macos-unique-functions-fixes`), reworked for `install/decoders.sh`.

- **A blessed snapshot could be undone at the next boot.** `com.apple.MobileSoftwareUpdate`
  sets the system volume back to a snapshot a few seconds after boot while Software Update has
  an update staged, and deletes every newer snapshot, the one `bless` just made among them
  (kernel log on Izzy's Mac, 2026-11-26). `install`, `repair` and `uninstall` now refuse a
  system volume that is set to go back to another snapshot than the one the Mac boots next
  (exit status 7), and `install` and `repair` refuse while an update is staged (a
  `com.apple.os.update-MSUPrepareUpdate` snapshot; exit status 8). `uninstall` goes on and
  notes it in the log.
- **A snapshot made from the wrong volume would not boot.** On Izzy's Mac the system volume
  held macOS 26.7.3 while the Mac ran 15.8.2. The scripts now refuse a volume that holds
  another macOS build than the one that runs, or that does not match the snapshot the Mac
  boots next in its macOS version file, `boot.efi` and boot kernel collection, kernel
  collections, number of extensions or video plug-ins (exit status 7). Unlike in Izzy's
  version, our own plug-ins and the Apple plug-ins a repair restores from Apple's sealed
  snapshot are allowed to differ, so that an install, repair or uninstall whose `bless`
  failed can be run again, as the messages say. The snapshot the Mac booted is read at `/`,
  since APFS refuses to mount it a second time (`mount_apfs`: "Resource busy", status 75;
  seen on Sequoia 15.8.3 and Tahoe 26.7.3). A Mac that boots the system volume itself
  instead of a snapshot is refused before anything is mounted (exit status 7).
- **bless is checked.** After `bless --create-snapshot` the new snapshot must be the one the
  Mac boots next, no revert may point elsewhere, and it must be the running macOS build with
  `boot.efi`, a kernel collection, Apple's video plug-ins and our plug-ins as asked, with the
  same links for apps that also encode (`System/Volumes/macOS/...`) as the volume. Otherwise,
  and also when `bless` fails, the Mac is set back to the snapshot it was going to boot and the
  command fails, so the app no longer reports success; if that fails too, the script says not
  to restart and prints the command to run.
- `RootTo` and `RevertTo` were checked in Tahoe's `diskutil` only. When `diskutil` does not
  give them, the scripts say what they could not check and go on: the new snapshot is the
  one `bless` added and that it is the root is taken from `bless`. A missing key alone never
  sets the root back, fails a run or prints "do not restart".
- **`uninstall --sealed`** (and `undo.sh --sealed`) sets the Mac back to Apple's own sealed
  snapshot without changing the system volume, only when that snapshot is the running macOS
  build, has `boot.efi`, holds none of our plug-ins and has the same boot files as the snapshot
  the Mac boots next (so that setting the Mac back after a failed `bless` is safe). `bless` is
  given the system volume mounted writable, not `/`, the way it worked in Recovery.
- `uninstall` makes a new snapshot when the snapshot the Mac boots next still holds our
  plug-ins or their links although the volume does not, and none when neither holds them. An existing mount
  on `/System/Volumes/Update/mnt1` is used only when it is the system volume and writable.
  `repair` no longer takes `com.apple.os.update-MSUPrepareUpdate` for Apple's sealed snapshot,
  and refuses a sealed snapshot of another macOS build (exit status 5).
- `check` has a new row, "No macOS update staged": a warning when an update is staged or
  automatic download of macOS updates is on.
- Every step of `install`, `repair` and `uninstall` is logged to
  `/var/log/ryzenstatus-gpu-decoders.log`, with the snapshots before and after `bless`.
- `tests/decoders_snapshot.sh` (run by `tests/run.sh`) runs `install`, `repair` and
  `uninstall` against a made-up system volume with stand-ins for `diskutil`, `mount`,
  `mount_apfs`, `umount`, `bless`, `csrutil` and `chown`, which `decoders.sh` takes only when it
  does not run as root (60 checks, the links included).

## GPU sensors 0.9.3 (host tests only, not booted)

- **The keeper is gone.** 0.9.1's keeper, which called
  `PEM_CWDDEPM_QueryPMLogData` from the kext's own worker thread through the power
  management object the driver had used, panicked this Mac twice on 2026-11-27 (02:42 and
  02:45, both while a remembered GPU profile was applied; one 34 s after boot). The library
  cleared a word of that object while the call was running: `PECI_LockPowerPlayOnly(pem[4])`
  succeeded and `PECI_UnlockPowerPlayOnly` then read `pem[4]` as NULL (CR2 0x180, RDI 0).
  0.9.2 checked the object before the call and could not see a clear in the middle of it, so
  the kext no longer calls into the library at all: `sampleNow`, `keeperStep`, their counters
  and the `Keeper` and `KeeperState` properties are removed, and the power management object
  is no longer stored. The kext still copies the PMLog the driver reads (the routed function
  is unchanged); the app reads the accelerator's `PerformanceStatistics` at least once a
  second while it holds a fan curve, an OD8 state or a raised power limit, which is what makes
  the driver read. 0.9.2's other fixes stay: the copy is dropped at sleep and teardown, and a
  ppCWDDE call is refused when the sleep or wake watcher did not route.
- The app's checked releases are 080, 081, 090 and 093; 091 and 092 are dropped (0.9.1 and
  0.9.2 panicked, and neither was published). A loaded GPUSensors older than the package this
  app carries, or outside that set, turns GPU control off and the page says to open the
  installer from the DMG and install the GPU package again: auto-update replaces the app but
  not the kexts.

## GPU sensors 0.9.2 (host tests only, not booted)

- **Kernel panic after a sleep (found on this Mac, 2026-11-27)**: a GPU profile loaded about five minutes after a wake started the keeper, which called `PEM_CWDDEPM_QueryPMLogData` with the power object stored before the sleep; its `pem[2]` was already NULL and the library faulted in `PSM_IsIPState` (page fault at 0x27c). The object seen while the GPU sleeps (ppSleep to the end of ppWake) is no longer stored, the stored one is dropped at every wake, and the keeper asks only once the driver read with an object after that wake. It also refuses an object whose `pem[2]`, `pem[3]` or `pem[4]` is NULL, and the pointer is now written before its sleep count and read after it (audit findings K2 and K3).
- A second review of the fix: the keeper checks the object right before the call, the PowerPlay object is dropped when the GPU goes away, and a ppCWDDE call is refused when the sleep or wake watcher did not route (findings F1, F3, F4; none of them reproduces the panic).
- The app's checked releases gain 092.

## Decoders 0.3.9 (not released; host tests only)

- The MPEG-2, VC-1 and MPEG-4 decoders now live through a system sleep the way AV1 and VP9
  have since 0.3.8. A session from before the sleep keeps its place in the plug-in: the
  pictures up to the next I picture are dropped with no error, that one starts a new session,
  and the pictures after it decode on it. Before, every picture of such a session was a
  malfunction, so VideoToolbox made a new decoder for each one and the stream stopped at the
  first picture after the wake.
- The picture that starts the new session is intra coded in all three codecs, so it decodes
  the same in a session that has seen nothing: an MPEG-2 I picture (ISO/IEC 13818-2 6.3.1), a
  VC-1 I or BI frame (SMPTE 421M 7.1.1.3) or an MPEG-4 I-VOP (ISO/IEC 14496-2 6.3.3). A GOP
  header's `closed_gop` says the pictures after the I need nothing from before it; with an
  open GOP, or with `broken_link` set, the leading B pictures predict from the previous GOP,
  which the new session never decoded, and are dropped too instead of drawn wrong.
- A driver call that fails, a command that does not finish and a firmware error are still a
  session stopped, as before: only a system sleep is something to rebuild from.
- VP9 refuses a frame whose reference picture is more than 2x smaller than the frame. The
  video engine predicts from such a reference wrong: the 1280x720 layer of the spatial-SVC
  vector `vp90-2-22-svc_1280x720_3` (320x180 reference, 4x) matched libvpx's per-frame MD5 on
  0 of 20 pictures, right only in its first 180 rows, while references 1.25x, 1.6x and 2x
  smaller or larger (`vp90-2-05-resize`, `vp90-2-06-resize`, `vp90-2-13-mv-with-scaling`)
  matched on 113 of 113. The frame is refused as a stream failure instead of showing a
  wrong picture; whether VideoToolbox then plays it with another decoder was not checked.
  Ratios between 2x and 4x were not measured and are refused too. The rule comes from Izzy's 1caa8b41 in vcn-video-decoders.
- A frame that fails, in VP9 and AV1, empties the reference slots it should have refreshed,
  so the frames that predict from them are refused ("missing reference") until a frame
  refreshes those slots, instead of decoding against older pictures.
- In AV1 and VP9, a `CreateContexts` failure during the rebuild after a sleep closes the
  session on the background teardown queue, like the success path does, never on the decode
  thread (24d1300a).
- Ending a session in MPEG-2, MPEG-4 and VC-1 now also clears its ramping state and dropped
  count; the sleep rebuild still sets ramping again right after it (24d1300a).
- The MPEG-2, MPEG-4 and VC-1 rebuilds after a sleep are bounded like the AV1 and VP9 ones:
  a stream that sends no intra picture is stopped as a device failure after 600 dropped
  frames, so the host can hand it to another decoder, instead of dropping pictures for as
  long as the stream goes without one (7e9c2940).
- The AV1 decoder refuses a reference picture of another bit depth than the frame (the
  sequence header changed mid-stream, and with it the depth the DPB is allocated at), failed
  like a missing reference so the host can recover, as VP9 already did (7e9c2940).
- The AV1 parser keeps the sequence header it has when a new one is refused (one cut short,
  say), so frames after it still parse with the stored header; a different valid header
  replaces it (0e6e5df5).
- The VP9 parser refuses a frame whose profile does not match the stream's bit depth (a
  profile 0 frame after a 10-bit profile 2 key frame, say), with the stream's depth as it
  was; libvpx ties the depth to the profile the same way (0e6e5df5).
- A queued close's log lines now say why the session was closed, not just "stuck" or
  "lost", so a session dropped after a sleep is logged with its real reason (7e9c2940,
  4e5fc126). The queued close keeps its own reference to the log it logs with (the close may
  give up the caller's last one) and never retains or releases the default log; where
  `os_log_create` returns nothing, the AV1, VP9 and legacy decoders fall back to that
  default log (7e9c2940, 4e5fc126).

## Decoders 0.3.8 (not released; host tests only)

- A review of 0.3.7 found five things to fix in the sleep work; this release is those fixes.
- A sleep that lands inside a decode call is no longer taken for a broken GPU. The clock the
  1 s timeout is measured on stops while the Mac is asleep, so the frame that was on the GPU
  when it slept times out right after the wake, and 0.3.7 stopped the session there with
  -12911. The session is now rebuilt the way any other failure after a wake is: the frame is
  dropped with no error, the frames up to the next key frame too, and the key frame decodes
  on the new driver (AV1 and VP9).
- The rule for where a session can start over is in one place per codec, with a test:
  an AV1 key frame that refreshes all eight slots; a VP9 key frame, or a VP9 intra-only
  frame that refreshes all eight and resets all four probability contexts
  (error-resilient mode or `reset_frame_context` 3), as in 0.3.7.
- The 15 s limit now also covers the first command on the rebuilt session. Right after a wake
  the engine can still take seconds, and 0.3.7 gave the fresh context the usual 1 s, which
  could stop a healthy session on its first frame.
- The old accelerator is now always closed on the background queue, not on the thread that
  decoded the key frame. The quiet path (the last command had finished) closed it inline,
  where the kernel's close of a video context can still wait after a wake.
- The replacement log line now says what the old driver objects cost (up to 96 MiB per
  replacement, not returned until the process ends), so the log accounts for them where they
  are left behind, not only when such a session is closed.
- A dead counter (`rebuilds`) is gone.
- The firmware-result rule of 0.3.7 is unchanged: a nonzero result on a session from before a
  sleep still forces the replacement. What each value means has not been checked on a GPU,
  so reacting to all of them is the safe side; the real sleep test measures whether a
  healthy wake ever reports one.

## Decoders 0.3.7 (not released; host tests only)

## GPU sensors 0.9.1 (host tests only, not booted)

- The readings keep up when nothing outside polls them. The driver reads the PMLog only when
  someone reads the accelerator's `PerformanceStatistics`, so with nothing polling it the kext's
  copy went stale and the fan watchdog refused a held curve, a raised GFX minimum or a raised
  power limit with "no fresh hotspot and fan readings"; the app worked around it by reading the
  statistics right before each write, and the owner's test script ran an `ioreg` loop every 0.5 s.
  While something is held, the kext's worker now asks the library for that reading itself, once a
  second, and stops as soon as nothing is held.
- It is the call the driver makes, not a new one: `PEM_CWDDEPM_QueryPMLogData`, the function the
  kext already routes (AMDRadeonX6000HWLibs 25G342, `0xf6322`): it clears the 2052-byte log,
  returns before touching the card when the GPU's IP block is off or hardware access is blocked,
  takes PowerPlay's lock and asks the power firmware for the metrics table. One message a second
  while something is held, nothing otherwise, on the worker thread with none of the kext's locks
  held. After a wake it only asks a power management object the driver itself read with since that
  wake.
- `Keeper` (what the keeper is doing, or why not) and `KeeperState` (`Tries`, `Samples`,
  `Refused`, `LastResult`) are published next to the readings. The app's read before each write
  (`GPUControlReadings.freshen()`) is no longer needed with this kext, and still does no harm.

## JPEG decoder 1.0.0 (RyzenStatus 1.90.0)

- New, optional, macOS 26.7.3 only: `VCNJpeg.kext` (`jpeg/`) and the VideoToolbox plug-in
  `JPEGVCNDecoder.bundle` (`decode/jpeg/`) decode JPEG and Motion JPEG (`jpeg`, `dmb1`) on
  the JPEG block of the VCN, which Apple's driver carries but never starts. Baseline 4:2:0
  and 4:2:2; anything else goes to Apple's software decoder.
- The kext creates the JPEG queue and a 128 MiB block of buffers (`vcnjpegpool=<MiB>`, 8 to
  128) when the driver starts its video queues, and powers the block only while pictures
  arrive: PowerPlay client 21 and the queue start with the first picture, both are given
  back two seconds after the last one.
- Off by default: `install/install.sh --with-jpeg`, or `install/jpeg.sh install` and
  `install/decoders.sh install --jpeg`. The package carries them only when built with
  `VCNVT_JPEG_DECODER=1`. The loader kext lists the JPEG plug-in too.
- It comes from the test kext that decoded through the same plug-in on an RX 6800 XT
  (4:2:0, 4:2:2 and `dmb1` at 1280x720, under 5 ms a frame, within 1 of FFmpeg). The
  product kext ran once on an RX 6800 XT with 26.7.3 (2026-11-25, started from a separate
  OpenCore config): four VideoToolbox cases decoded on the GPU at 74 to 75 dB against the
  reference, 90 frames through `avconvert`, and the block powered off two seconds after the
  last picture.
- `install.sh --with-jpeg` takes the kext as installed only when the config.plist it installs
  to lists it: a kext started from another config file (one picked in OpenCore for one boot)
  was skipped before, though the next normal boot would not load it.

## GPU sensors 0.9.0 (RyzenStatus 1.90.0; host tests only)

- A program may now hold a raised GFX minimum clock (OD8 id 1) with the rest of the OD8
  state: `gpucontrol hold gfxmin 1500 -- <command>`, `gpucontrol check gfxmin 1500`. It is
  taken only inside the card's own range for it (the 0x9f entry: 500 to 2800 MHz on the test
  RX 6800 XT, stock 500) and never above the GFX maximum of the same state (the stock one, or
  the lowered one held with it): the driver's own rule (`PhwComm_OD8_SetGfxClockLimits`: both
  requested, each in its range, minimum at most the maximum). Anything else is refused with
  the new reason `GfxMinRange` (12), never clamped. It goes back to stock in the same cases
  as the rest of OD8 (release, close, 30 s of silence, a wake), through the same stock pair.
- It is the first setting that can make the card warmer at idle, so it is taken only while
  the fan watchdog has fresh readings, and the watchdog runs while it is held: 95 C, or no
  readings for 10 s, puts stock back and turns writing off. The "too hot with the fan under
  90 %" rule stays with a held curve, because the stock fan climbs slowly by design.
- The read-back allows the minimum to read up to 25 MHz lower than sent, never higher, as
  for the maximum. Whether the firmware ever rounds it is not known yet.
- The channel stays version 2: `setOd8` takes 14 scalars (the 14th is the minimum) as well as
  the 0.7.0 form of 13, `status` sets flag 512 (`kFlagGfxMin`), `OD8WriteState` gains `Held`
  bit 16, `GfxMinHeld` and `Takes` (23: what `setOd8` takes). An older kext refuses the
  14-scalar form with a wrong-count error; `gpucontrol` and the app send it only with a
  minimum.
- A lower GFX voltage (OD8 id 37, the firmware's `VddGfxOffset`): `gpucontrol hold volt 1050
  -- <command>`. Read end to end in HWLibs 25G342: the driver offers it with
  `PP_OD8VoltageSliderSupport` (the Navi 21 default, 1) as a range from swsmu+328 to swsmu+332
  (881 to 1075 mV on the test card, stock 1075), stages value minus the top as the OD table's
  `VddGfxOffset` (int16 mV, written whole to the firmware) and reads it back as top plus
  offset. So it is a millivolt cap that moves the whole voltage curve down, and it cannot go
  above the top. Linux writes the same field and needs SMU firmware 58.41.0 or later (the
  test card: 58.76.0). The kext takes it lower only (at or below stock, at or above the card's
  minimum) in 25 mV steps from stock, reads it back exactly, and sends the stock value in
  every other call so a way back never leaves an offset behind. Refused: `VoltRange` (13);
  not offered or not allowed now: `NoFeature`.
- Raises, only when the request asks for them and only inside the card's own OverDrive
  range: a GFX maximum above stock up to the 0x9f maximum (2800 MHz here) with `setOd8` flag
  4, `gpucontrol hold gfxmax 2500 overclock -- <command>`; and a power limit above the
  start-up one with `set`'s new 3-scalar form (flag 1), `gpucontrol hold power 260 raise --
  <command>`, up to `PowerRange.CeilW` = start-up limit x (100 + the 0x9f power percent) /
  100, the way Linux takes `power1_cap_max`, the percent cut at +15 (261 W on the test card,
  +9 %). The driver's 0x6e path has no ceiling of its own (it sends SMU message 0x32 with the
  watts as given), so this is the only one. One step past either maximum is refused
  (`GfxRange`; the new reply 21 `AboveCeiling`). Each raise is taken only while the watchdog
  has fresh readings (new reply 22 `NoReadings` for `set`) and is held under it: 95 C or no
  readings for 10 s puts stock back and turns writing off (new `WriteOff` 16
  `PowerWatchdog` for the power limit).
- The channel stays version 2: `setOd8` also takes 15 scalars (the 15th is the voltage),
  `set` also takes 3, `status` sets flags 1024 (`kFlagVolt`) and 2048 (`kFlagRaise`),
  `OD8WriteState` gains `Held` bits 32 (voltage) and 64 (GFX maximum above stock), `VoltHeld`,
  and `Takes` 119; `PowerRange` gains `CeilW`. An older kext refuses the new counts.
- Not added, and why (read in the 25G342 driver, 2026-11-25): the memory maximum (id 8) and
  fast memory timings (id 14, AC timing). Both start with `PhwComm_OD8_StartMemoryOverclock`
  -> `PECI_StartGPUMemoryOverclock`, an IRI call 0x110018 to the display driver, and on macOS
  that interface is `AtiAppleDalServices::dalIriFunction`, which has no case for 0x110018 (nor
  0x110019, the end) and answers status 1, so the start fails. A memory maximum then makes
  `PhwComm_OD8_ApplySettings` return before the OD table is written (the whole call fails
  and the new clock stays staged), and fast timings are recorded but never programmed
  (nothing could be read back). Also not added: the fan minimum speed (id 10) and fan target
  temperature (id 12), which the driver does not offer while the fan curve is offered
  (feature 0, and `PhwComm_OD8_SetGenericSetting` skips a setting whose feature is 0).
- `gpucontrol status` names a held GFX maximum above stock "GFX max raised" (it said
  "lowered" for every held maximum) and shows a held voltage as "GFX voltage lowered".

## Decoders 0.3.7 (RyzenStatus 1.90.0)

Everything since 0.3.5, the last release. The sleep part was host-tested only; the rest as
said in each item.

- Colour and HDR metadata: every AV1 and VP9 picture now carries its colour primaries,
  transfer function and matrix, plus the mastering display colour volume and content light
  level when the stream or the container has them. Before, BT.2020 PQ video was shown as
  untagged video (washed out, no HDR). AV1 takes them from the sequence header first and the
  container where the header says nothing, and keeps the `HDR_MDCV` and `HDR_CLL` metadata
  OBUs (a cut or unknown one changes nothing); VP9 takes the container first, then the
  bitstream's `color_space` (VP9 has no transfer function of its own). Host tests only; not
  run on the GPU yet.
- New, optional, macOS 26.7.2 and 26.7.3 (and 26.7.4, same driver code): MPEG-2, VC-1 and
  MPEG-4 part 2 decoders (`decode/mpeg2/`, `decode/vc1/`, `decode/mpeg4/`), installed only
  with `install/decoders.sh install --legacy` or `install/install.sh --with-legacy-decoders`;
  installed, they replace Apple's decoders for these formats. Run on an RX 6800 XT with 26.7.3
  through VideoToolbox: VC-1 bit-exact (advanced profile I/P/B, WMV3 main, 1080i frame and
  field interlaced), MPEG-2 frame pictures 58.8 dB or better, MPEG-4 I/P 59 to 67 dB.
  Refused before the GPU: MPEG-4 B-VOPs (they stall the firmware, on Linux as well) and MPEG-2
  field pictures (the firmware writes their chroma as zeros; Mesa does not decode them on this
  card either).
- MPEG-4: a B-VOP whose TRD is 0 is never sent (direct mode divides by it), the size goes to
  the firmware aligned to 16 as Mesa does (1920x1080 as 1920x1088; the pictures keep the real
  size), and the quantizer matrices always go in stream order.

- A system sleep. 0.3.6 made things worse in the first real sleep test on this Mac (RX 6800 XT, Tahoe
  26.7.3): it noticed the sleep (132 s asleep), but every session from before it then
  failed all its frames with -12911, and the new sessions after the wake lost their first
  frames to the refusal below. The same test with 0.3.5, which knows nothing of sleeps,
  kept decoding on the old sessions after the wake with every frame matching its reference.
- So an AV1 or VP9 session from before a sleep now keeps decoding, as 0.3.5 did, and at its
  next key frame (AV1: a key frame that refreshes every reference slot; VP9: a key frame, or
  an intra-only frame that refreshes every slot and resets every probability context) its
  driver objects are replaced inside the same decoder: the old accelerator is closed without
  the driver's own teardown and a new accelerator, driver, context and bitstream pool are
  opened, and the key frame decodes on them. No frame is dropped and the host sees no error.
- Only when the old session fails after the wake (a driver call, a command that does not
  finish, a firmware error) is it replaced at once; that frame and the ones up to the next
  key frame are then dropped (no picture, no error), at most 600 of them. A command that did
  not finish has its accelerator closed on the background thread. Right after a wake a
  command on the old session may take up to 15 s instead of 1 s (in the test one frame of
  each decode took about 10 s and then decoded correctly).
- -12911 is left for a replacement that fails, or no key frame within those 600 frames.
- A new session no longer refuses to open while one from before a sleep is still open.
- The MPEG-2, VC-1 and MPEG-4 decoders are unchanged: their sessions from before a sleep
  still stop as in 0.3.6.
- Each replacement leaves the old driver handle and its bitstream pool (up to 96 MiB) in the
  process, as the quiet close already did.

## Decoders 0.3.6 (not released; replaced by 0.3.7)

- A decode session from before a system sleep is no longer used after it. A user reported
  that with the AV1 and VP9 decoders a wake from sleep hung the Mac a while later, with
  glitches before it, and that a VP9 video came out red and broken in Chrome right after a
  wake while Safari played it fine. Apple's kernel driver keeps a decoder's video context
  across a sleep but restarts the video engine under it, and nothing tells the program
  (see "A system sleep" in `docs/how-it-works.md`). The plug-ins now notice a sleep from the
  time the Mac spent asleep or the time of its last wake, with no notification. A session
  opened before it writes and sends nothing more: its frames fail as a malfunction
  (-12911), so VideoToolbox makes a new session, and the host gets a working decoder again
  or falls back to software. Closing such a session leaves out the driver's own teardown,
  which would send the restarted engine a command for the lost session and wait for it
  with no time limit; only the accelerator's connections are closed, on a background
  thread. The MPEG-2, VC-1 and MPEG-4 decoders share the code and get the same.
- While such a session is still open in a process, no new session opens there, in any of
  the plug-ins: VideoToolbox decodes the new stream in software until the old sessions are
  closed. The reporter's log showed why: a browser's decoder process kept two VP9 sessions
  open across a sleep, the AV1 session it opened after the wake never decoded a frame, and
  the Mac hung after the next wake.
- `vtvp9test` has `-renew` (a new session for every `-loop` pass, in the same process) and
  prints a line per pass with the time; `vtav1test` gets `-loop` and `-renew` too. They are
  for the sleep test in `docs/testing.md`.
- Not run across a real sleep yet.

## macOS 26.7.4 (25G422) (RyzenStatus 1.90.0)

- Decoders: `AMDRadeonVADriver2` of 26.7.4 has a new UUID,
  `F7D8F5849EC139DB857C769697294957`, added to `kValidatedDrivers` in `decode/av1/vcnav1.c`,
  `decode/vp9/vcnvp9.c` and `decode/common/vcnlegacy.c` (MPEG-2, VC-1, MPEG-4), and 25G422 to
  `install/validated-builds.json` with `av1`, `vp9` and `legacy` set to `"untested-on-gpu"`
  and `jpeg` false (the VCNJpeg kext knows only 26.7.3's HWLibs and AMDRadeonX6000). Checked from the installer before updating (its cryptex
  rebuilt with `rawpatch`): the driver's 2760 functions are identical to 26.7.3's and every
  section is the same except one Apple build path in `__cstring`. Not decoded on a card on
  26.7.4 yet. New plug-ins mean new code directory hashes, so the loader kext must ship with
  them.

## Decoders 0.3.5 (RyzenStatus 1.89.0)

- The `stats` line's slow-frame count now uses the stream's own frame time. It used to count
  every frame whose queue wait plus decode passed a fixed 16.7 ms, so a 30 fps video showed
  60 to 80 "slow" frames out of 120 while it played with time to spare (a user's 4K30 log
  on r/hackintosh), and queue waits, which are normal with up to four frames in flight,
  made 60 fps look worse than it was. Now a frame counts only when its decode alone takes
  longer than the frame time, read from the sample's duration or, when the caller gives
  none, from the step between presentation times (steps over 100 ms are seeks and are
  skipped; 60 fps is assumed until a time is known). The line shows the average frame time
  it used over those 120 frames: `decode over frame time (avg 33.4 ms) 0`. Samples that
  carry only a hidden frame (FFmpeg sends those one by one) do not change the frame time,
  and a new session learns it again. Decoding itself is unchanged.
- The frame time is the stream's, not the wall clock's: at 2x playback each frame really
  has half of it, so a frame can count as fine and still arrive late.

## GPU sensors 0.8.1 (RyzenStatus 1.88.0; host tests only, not booted)

- Readings older than 5 s are no longer published. Before, a failed read, a sleeping card or a
  powered-down GPU left the last PMLog copy in `Sensors`, `Units`, `PMLog` and `SampleAgeMs`
  for good; the app already hid it after 5 s, but ioreg and scripts saw the old numbers. Now
  those four properties go away until Apple's driver samples again. `Samples` keeps counting
  since boot.
- The kept copy is dropped on wake, so a reading from before the sleep cannot show up as
  current after it. This rides on the GPU control's wake route; with `-gpuctloff` the 5 s
  rule still applies.
- The kext still never reads the GPU itself: it only copies what Apple's driver asked for,
  and the GPU control already refuses driver calls between sleep and wake.
- The GPU control no longer waits at shutdown or restart for a driver call that is still running, and waits at most 2 s when the GPU goes away. Before, a stuck call could hold that step forever. It is not the cause of the known restart hang after a sleep, which started before the GPU control existed.

## Decoders 0.3.4 (RyzenStatus 1.88.0)

- The VP9 decoder now declares a rating (`VTRating` 400 in its `CMMatchingInfo`, the value
  Apple gives its own hardware decoders). On a Mac with an Intel iGPU of the Kaby Lake or
  Ice Lake families active next to the Radeon, macOS also offers Apple's Intel VP9 decoder
  (AppleGVAVPXDecoder, which needs the iGPU's `IOGVAXDecode` key). Both declared the same
  codec, hardware and version, and VideoToolbox breaks that tie by an internal hash order
  that put Apple's first; on a user's Mac with a UHD 630 it decoded one frame and stalled,
  so ours never got the video. Read in VideoToolbox with IDA (Tahoe 26.7.x and Sequoia
  15.8.2): candidates are sorted by GPU preference, Apple-internal flag, then `VTRating`,
  then the hardware flag, and a missing rating counts as 0. Checked through the real
  selection code with two stand-in decoders: with the rating, ours is tried first. If ours
  fails to start, VideoToolbox still falls back to Apple's. Macs without such an iGPU see no
  change. Not run on a Mac with an Intel iGPU.
- The AV1 decoder moves to 0.3.4 with it; macOS has no Apple AV1 hardware decoder to
  compete with, so its only changes are the header check and the shift guard below.
- Both parsers now refuse frame headers outside the format's limits: an AV1 frame with more
  than 14 luma or 10 chroma film grain points, or a VP9 frame with more than 64 tile
  columns (libvpx refuses those too). Such streams were never valid; the hardware only has
  room for 14 and 10 grain points. The AV1 parser also refuses a subexponential value
  (`decode_subexp`) long enough to shift an int past its width, instead of overflowing. A
  refused header leaves the reference frames as they were, as for any other bad header.

## Decoders 0.3.3 (RyzenStatus 1.86.0)

Run on an RX 6800 XT with Tahoe 26.7.3 on 2026-11-21: YouTube 4K60 in Safari, AV1 and VP9,
decode about 6.5-7 ms per frame and no firmware errors; ffmpeg 9.1 through VideoToolbox on
1080p clips with 139 (AV1) and 22 (VP9) hidden frames, every frame the same as software
decoding, one session per clip. The items below were first checked on the CPU, against a
made-up driver.

- Each session now releases its accelerator with `AVD_DestroyAVDAccelerator`, which the
  driver exports and the decoders never called. Read in the 25G342 driver (IDA):
  `DeleteDriver` does not release it, and Apple's own decoders (AppleGVA) call
  `DeleteDriver`, then `AVD_DestroyAVDAccelerator`. Each accelerator holds three IOKit
  connections to the GPU driver (device, shared memory, video context), so every session
  until now left three of them open until the process ended. Chrome decodes every video of
  every tab in one long-lived process; this fits a user's report of videos that sometimes
  would not start until Chrome was restarted, but that this was the cause is not shown.
  The accelerator is also released when a session start fails after it was made. A driver
  build without that export is logged once and the session goes on as before.
- The teardown order is Apple's: delete the context, free the bitstream pool, delete the
  driver, destroy the accelerator, release the service. The pool is freed only when it was
  allocated.
- A sample that fails because the GPU did not finish a command, or because a driver call
  failed, is reported as `kVTVideoDecoderMalfunctionErr` (-12911) instead of
  `kVTVideoDecoderBadDataErr` (-12909), so the host can fall back to another decoder. Bad
  data is kept for streams that cannot be decoded as they are; a pixel buffer that cannot
  be made is `kVTAllocationFailedErr`. A failed driver call now stops the session like a
  timeout: nothing more is sent, later frames fail at once.
- A session whose command never finished is closed on a background queue, with a log line
  before and after. Read in the driver: deleting its context sends the engine a
  destroy-session command and waits in the kernel for it, behind the stuck one;
  `DeleteDriver` does the same for any context left, and `AVD_DestroyAVDAccelerator`
  waits for the video context first. VideoToolbox's invalidate no longer waits for that.
  The session's pictures are released only after the driver is done with them. A failed
  `QueryAVDCommandStatus` is handled the same way: the command went out and may still be
  on the GPU. Once such a close is queued, the plug-in stays loaded until the process ends,
  so the queue never runs code the host has unloaded.
- The first non-zero firmware result of a session is logged at once (error level, with
  the value); the count stays in the `stats` line.
- Session start and end lines give the counts of this process: sessions started, ended
  and still live (the end line is at info level: `log show --info`). A start that fails
  is not counted.
- VP9: the wrapped copy of the driver's factory class is built once instead of at every
  session start; a driver whose factory class changes fails the session start instead.
  The check that stops the process when the AV1 processor class is not the expected one
  now logs a fault line first.
- A session start that fails leaves no format behind, and `canAcceptFormatDescription`
  answers no for a decoder with no session, after invalidate or after a device failure, so
  VideoToolbox makes a new decoder instead of reusing a dead one. It no longer waits for a
  frame being decoded: it used to wait behind the GPU, up to the one-second limit.
- A session start sets up its new session (configuration, pixel buffer attributes) before
  anything else can reach it. A start that an invalidate overtakes closes the new session
  again and returns `kVTInvalidSessionErr`, instead of leaving it open on a dead decoder.
- New test `decode/tests/sessiontest.c` (both codecs, made-up driver): every part released
  once and in order, also after each failed create step and after a stuck command or a
  failed `QueryAVDCommandStatus` (closed on the background queue, not on the caller's
  thread); a pool with a missing buffer; a failed accelerator create that leaves its
  result set; a driver without the destroy export; device and stream failures.
  `plugintest` checks the malfunction and out-of-memory statuses, that no format is
  accepted after a failed start, a device failure or invalidate, that
  `canAcceptFormatDescription` does not wait for a running decode, and a start that
  invalidate overtakes. `vcn_wait_command` moved to `decode/common/vcnsession.c`.
- Second review, fixed on the CPU only (not run on a GPU, nothing loaded in the system):
  - The accelerator is asked for the one service it gets: `validMask` 1 (`services[0]`)
    instead of 0xffffffff over an array of eight. Read in the 25G342 driver (IDA,
    `AVD_CreateAVDAccelerator`): it opens only `services[index]`, refuses with 5 unless
    bit `index` is set and that entry is not 0, and never reads the mask again. AppleGVA
    passes 0xffffffff, which passes the same check. Not checked on the GPU: no real
    `CreateAVDAccelerator` has run with the new mask.
  - Read in the driver, and written down in `decode/common/avd.h` with the addresses: a
    failed `CreateAVDAccelerator` frees the accelerator itself and leaves the result NULL,
    so the session destroys nothing (what it did before, now read rather than assumed);
    only after a failed `initDriverCapability` does the driver leave its three IOKit
    connections open, and no caller can release them. A failed `CreateDriver` returns no
    handle and keeps what it made; there is nothing to delete. A bitstream pool that fails
    part way is freed by the driver itself, and a second free would crash, so the session
    still frees only a pool whose allocation returned 0.
  - An invalidate, or the last release, on another thread no longer returns while a
    `decodeFrame` call is still on its way into the queue (waiting for a slot): it refuses
    new frames first, waits for the calls already inside, then drains the queue. A call
    that gets its slot after invalidate began refuses its frame (`kVTInvalidSessionErr`),
    and `canAcceptFormatDescription` says no from the moment invalidate begins. Invalidate
    from inside the output callback waits for no call, since a call waiting for a slot may
    be waiting for that very frame. New `plugintest` case: a decode held between its slot
    and the queue while another thread invalidates; it fails on the earlier code. Another
    holds a decode after its check for invalidate and before it queues its frame:
    invalidate waits for it and the frame is emitted (a guard; it fails if the call leaves
    the count before queuing). Whether VideoToolbox ever calls `decodeFrame` while
    invalidating is not known.
  - The last release from inside the output callback (finalize on the decode queue, which
    can wait for nothing) no longer frees what the frames still queued and a call waiting
    for the queue go on to use: that state lives apart from CoreMedia's storage, counted,
    and the last one out frees it; the session ends once, under the decode lock, and the
    frames left emit nothing. New `plugintest` case: finalize from the callback with two
    frames queued and a synchronous decode waiting on another thread; it checks that
    nothing more is emitted, every sample is let go of and the session ends once, not
    during a decode, and the address sanitizer stops it on a use after free. On the
    earlier code it stops inside finalize, where libdispatch traps on the semaphore freed
    while frames still hold slots. Whether VideoToolbox ever releases a decoder from inside
    its output callback is not known.
  - VP9: a driver handle whose VAContext pointer is NULL fails the session start instead
    of being read through.
  - `sessiontest` also checks the release order after each failed create step, that no
    command is sent after a failed `ScheduleAVDCommands`, the service request as the
    driver checks it, and (VP9) the NULL VAContext.
- GPU test programs: `vtchurn` registers the bundle under its own decoder ID and its
  sessions ask for that one, so an installed plug-in cannot serve them; its growth is per
  session that started. `decode_ivf` and `decode_vp9` wait at most 30 s for a stuck
  session to close, then say so and exit with status 1.

## Decoders 0.3.2 (not released)

- Each decode command is waited for with a limit of one second. The driver's own wait has
  no time limit in user space (read in the 25G342 driver), so a command the GPU never
  finished could hold the session; after a kernel timeout it might also come back as done
  with the result of an earlier frame (read, not seen). Now the decoder asks without blocking, about every
  quarter of a millisecond, and only makes the blocking call once the command is done. A
  command still running after one second stops the session: nothing more is sent to the
  GPU, and every later frame of that session fails at once.
- The firmware's result for each frame, which was never read, is counted and shown in the
  `stats` log line as "firmware errors". The frame is not refused for it yet: what each
  value means for the picture has not been checked on a GPU.
- The query entry's second field was taken for a poll interval (and could be set with
  `VCNAV1_QMODE`); the driver never reads it. The setting is gone.
- New test `decode/tests/waittest.c`: the wait against a made-up driver, timeout included.

## Decoders 0.3.1 (not released)

- A call made from inside the output callback (finish delayed frames, invalidate, a
  synchronous decode) trapped, and more asynchronous decodes than the queue holds hung
  for ever. They now run without waiting for the queue that is running the callback, and
  finish delayed frames also waits for frames queued from the callback meanwhile.
- After invalidate, frames are refused and nothing more is emitted. A second session
  start no longer leaks the first decoder session. A format of another codec with the same
  size is no longer accepted. A NULL sample, format or result pointer is refused, and a
  failed allocation in the factory is an error instead of a decoder without a queue.
- AV1: a temporal unit that shows no frame is emitted as dropped, with no error, as VP9
  does. A sample that fails after showing a frame hands back no picture (both codecs).
- AV1: a sequence header inside the stream is checked like av1C (profile 0, 8 or 10 bits,
  4:2:0) before anything goes to the GPU; it was only checked in av1C. A frame inside the
  av1C configOBUs is refused instead of decoded at session start, and an unsupported
  sequence header there refuses the session, so VideoToolbox can pick another decoder.
- AV1: a reference slot that a header emptied is no longer handed to the driver with its
  old DPB index, which could be the slot the frame was being decoded into. A frame too big
  for a bitstream buffer or with a tile out of range is refused before a DPB slot is taken.
- VP9: an inter frame whose reference has another bit depth is refused (the driver would
  allocate its DPB again at the new depth while the frame reads from it). A refused
  header leaves the colour config, loop filter deltas and segmentation as they were. A
  frame that ends where its headers end, with no tile data, is refused.
- Both: every bitstream buffer of the driver pool is checked at session start, the
  session size is checked before it reaches the driver, and a pixel buffer without an
  IOSurface is refused. When memory runs out while the pixel buffer attributes are built,
  the session start fails instead of going on with half of them (or with none).
- New tests in `tests/run.sh`: `vp9state` (refused VP9 headers) and `plugintest` (the
  VideoToolbox side of both plug-ins with a stand-in decoder session). The parsers read the
  public test streams exactly as 0.3.0 did. Nothing of this was run on a GPU.

## Installers and gpusensors (not released)

- `encoder.sh --efi` now takes only a partition like `disk0s1` or `auto`, the check
  `install.sh` and `undo.sh` already make; anything else stops with a usage error before
  anything is changed (b8e36c28).
- `undo.sh` no longer takes another EFI in the place of the one OpenCore started from when
  that is not an EFI partition: the encoder step is left out of the plan and the printout
  says to run `install/encoder.sh uninstall --efi diskNsM` by hand (b8e36c28).
- The access-control-list checks of `common.zsh` (`gpu_dir_unsafe`) and `sensors.sh` see an
  entry that also has extended attributes: they look at the ACL lines `ls -lde` prints after
  the first one, where an `@` for the attributes used to hide the `+` for the ACL (b8e36c28).
- The "Done before it:" line of `install.sh` spells "gpucontrol and gpusensors" out for the
  `tools` part itself, so the list names every part however many ran before; the old
  substitution inside the join only matched a list of exactly one (b8e36c28).
- `efikext.zsh` removes a kext's install record only after the `config.plist` check that can
  still stop the uninstall, so a run that changes nothing leaves the record, and `check`'s
  answer with it, as it was (b8e36c28).
- `encoder.sh` cleans up through one exit trap at the top of the script: the one it set
  inside `do_install`/`do_uninstall` was function-local and stopped at its first function
  call when an exit unwound through it, so the staged copy of the package stayed in
  `/private/tmp` on every failed or interrupted run (64de787e).
- `sensors.sh uninstall` says so when it cannot write the removal record: until the restart,
  `check` cannot tell the kext was removed here (24d1300a).
- `install.sh` unmounts the EFI partition it mounted while looking for OpenCore when the run
  is stopped with Ctrl-C (or killed) during that search, instead of leaving it mounted
  (74f6d771).
- `decoders.sh install` and `repair` copy each plug-in under another name, check it, and only
  then put it in place of the old one: a copy that fails half way leaves the installed plug-in
  as it was. The system volume they mount is unmounted again when they end.
- The `config.plist` editor (`install/ocentry.c`) checks every allocation, and a path too long
  for its temporary or backup name stops with an error instead of using a cut name.
- `undo.sh` also finds the encoding fix's kext on a mounted EFI when the service is gone and
  the kext is not loaded, refuses an `--efi` value that is not a partition like `disk0s1`, and
  prints its `--efi` errors (they started with "--", which `print` took for an option).
- `check.sh --help` prints its help like the other tools (it was refused as a usage error).
- Run with sudo, safer: `decoders.sh repair` mounted Apple's snapshot on a fixed folder in
  `/private/var/tmp` and used whatever was already mounted there, so another user could have
  put their own plug-ins in its place; it now mounts on a new folder of root's (`mktemp`)
  and removes it after. The quarantine flag is cleared with `xattr -s`, so a link in the
  package no longer makes root clear it on the link's target. The `config.plist` editor
  makes its temporary file new (`O_EXCL` after removing the name), so a link planted at that
  name is not written through (checked: the link's target stays as it was). Every installer
  runs the system's own tools only (`PATH` set in `common.zsh`), whatever PATH sudo kept.
- `gpusensors` read each property on its own, which returns what the last whole read of
  the kext's properties left (by `ioreg -l`, say), so it could show the same reading for
  minutes. It now reads the whole table once per run: fresh, and one moment for all.
  It also takes macOS's readings from the accelerator with AMD's keys, not from an
  Intel iGPU, and refuses `--watch` intervals that are not numbers from 0.1 to 3600 and
  two modes at once.
- Installers: an option that takes a value refuses an empty one (`--efi-folder ""` used to
  fall back to the booted EFI), and `--json` only goes with `check`. JSON output escapes
  tabs and line breaks.
- Kext install on the EFI: when an entry with other settings is replaced, a failed add
  puts config.plist back as it was, and Ctrl-C is held back between the two edits; the
  free-space check counts config.plist; leftover `.new`/`.old` folders are cleaned. A
  failed delete in uninstall is an error, not "Done."; an unmount Spotlight holds is
  tried again.
- `sensors.sh check`: a library without the PMLog function is a FAIL, not "could not look";
  with no build it says "(not built)" and no longer calls the EFI copy outdated; a running
  kext with FAIL checks says that they stop a new install. `loader.sh check` does the same,
  and says it cannot tell whether an EFI kext lists the plug-ins when none are built.
- `decoders.sh install` right after `loader.sh install` failed: the loader had unmounted
  the EFI, and only mounted EFIs were looked at for a loader waiting for the reboot. As
  root it now also looks into the unmounted ones (read-only, unmounted again), and checks
  the entry with kextentry (enabled, after an enabled Lilu).
- `decoders.sh`: install checks Apple's plug-ins on the volume it writes, not only on the
  live one; repair removes a loose `Contents` of any kind and completes an Apple bundle
  that is there but incomplete; uninstall with nothing installed no longer makes a boot
  snapshot; "installed" says unknown, not outdated, when there is no build to compare.
- `encoder.sh`: a disabled entry, one before Lilu, other settings or a disabled Lilu no
  longer count as "listed"; install refuses such an EFI before changing anything (it used
  to install the service and the kext and then fail at the config edit). "Installed and
  working" also needs the running kext to be the package's version and active. The EFI is
  unmounted however a run ends, and uninstall no longer needs Lilu on the EFI.
- `check.sh` ends with 0 only when the decoders work now; ready (install) and installed
  (reboot) end with 2, as its help says.
- Options that do nothing with a command are refused: `--efi` with `check`, `--force`
  outside install and repair. Replacing an EFI entry leaves one backup, not two.

## GPU sensors 0.8.0 (RyzenStatus 1.86.0)

Booted on an RX 6800 XT with Tahoe 26.7.3 on 2026-11-21 and driven from the GPU control page:
the card's own power range (225 to 240 W), a refused 220 W, back to the start-up limit, the
GFX maximum at 2300 MHz, the fan curve with zero RPM off, and closing changes without a
password. `controltest` checks the rest on the CPU.

- `Write` says what a program holds. It said "a program holds a lower limit" for a fan or
  clock change too, because one program holds one thing at a time and both count as a
  change. Now: "holds a lower limit" only when a lower power limit is confirmed, "holds a
  fan or clock change (OD8Write); the power limit is the start-up one" for an OD8 change,
  and "is setting a limit" while a power request is still on its way.
- `disarm` (channel selector 6, `gpucontrol disarm`) closes writing again without a
  restart. Any program may call it, administrator or not: closing can only make it safer,
  and opening again still needs `arm` as root. It is refused with its own answer
  (19, "a change is still applied or being handled") while a program holds a change, a way
  back runs, a request is waiting or running, or a power limit or OD8 state may not be back
  at its start-up value (an answer only waiting to be collected does not count). Afterwards every change is
  refused as before `arm`, and `arm` opens it again. An older kext refuses the selector.
- The minimum power limit is the card's own, as Linux amdgpu computes it
  (`sienna_cichlid_init_ppt_limits`): the start-up limit less the lower bound of the OD8
  power percent from the first clean 0x9f after boot, integer division. It was a fixed 200 W.
  On the test RX 6800 XT (240 W, -6 %) the floor is 225 W, so 200 to 220 W are now
  refused and 230 W is the only lower value. Until the floor is known (OD8 not read cleanly,
  an odd first read, or a power entry not as expected) every lower request is refused
  (answer 20, "the card's minimum power limit is not known"; above the start-up limit is
  still "above the start-up limit"); going back to the start-up limit never
  needs it. A card without the power percent feature takes nothing lower. New properties
  `PowerRange` (`FloorW`, `MaxW`, `StepW`, `PercentMin`, `PercentMax`, `Known`; also on a
  read-only card) and `PowerRangeState`. The 200-300 W check of the start-up read stays (it is a read check).
- An RX 6900 XT (73BF rev C0) is now read like the RX 6800 XT (routes, start-up limit, OD8,
  stock values, power range) and never written: new `WriteOff` 15, `ReadOnlyCard`, set from
  the card scan on; `arm`, `set` and `setOd8` answer "off" for it, the boot profile is not
  applied, and the senders of 0x2a, 0x6e and 0xa1, the way back, the off-back and the
  watchdog each check it again. `Write` and `OD8Write` say "read only" (and "waiting for the
  driver's library" until it comes). A later reason that also stops the reads replaces 15
  in `WriteOff`; a C0 next to another Navi 21 is `NotOneCard`.
- `set` and `setOd8` answer "off" and then "not armed" before they look at any value they
  carry: an absurd value no longer gets "above the start-up limit" or "malformed" from a
  closed or read-only control.
- `setOd8`'s GFX clock is no longer cut at 5000 MHz on the wire; only a value the 32-bit
  field cannot carry is malformed (2^32 is still refused, never read as stock). Its first
  check is the card's stock maximum.
- Channel version stays 2: the selector and the answers are only added.
- `readBackMatches` is gone: no code ever called it (the 0x6e is confirmed by the
  `smu_11_0_7_set_power_limit` watcher, `classifySend`); its comment described a read-back
  the kext never did. Since 0.5.0.
- `controltest` runs 336 checks (was 277).

## GPU sensors 0.7.2 (not released; booted on an RX 6800 XT 2026-11-19, no OD8 write sent with it)

- The fan watchdog's limit at any fan speed is 95 C (was 85 C). A 5 minute load at stock
  (gpubench --sustain 300, 240 W, 2026-11-19) passes 85 C after 80 s and ends at 90-91 C
  with the stock fan at 96-100 %, so 85 C would have taken every curve back in any load
  longer than that, with stock just as hot. The other rule is unchanged (75 C or more
  with the fan under 90 % for 5 s).
- `controltest` runs 277 checks (was 276).

## GPU sensors 0.7.1 (not released; booted and run on an RX 6800 XT, 2026-11-19)

Run on the card: zero RPM off, a fan curve during a 60 s load, GFX max 2300 MHz during a
60 s load, all three in one call, a power limit and an OD8 change at once (refused), and
zero RPM off and the curve each held across a sleep. Ten changes, ten ways back, the
replay list empty every time, no new lines in the GPU's kernel log. Results in
`sensors/README.md` ("What has been checked").

- `gpucontrol od8` and `check` read OD8 from one copy of the whole property table; a
  single key returned what the last whole read left, so `od8` showed the values from
  before a change while it was held.
- The fan curve must reach 100 % at 48 C or below (was 50 C): test 0 on the card
  (2026-11-19, gpubench 60 s at 240 W, stock fan) measured the hotspot 16 to 22 C above
  the edge sensor at load (median 18), and the kext now takes the 22.
- `controltest` runs 276 checks (was 275).

## GPU sensors 0.7.0 (not released; booted on an RX 6800 XT 2026-11-19, no OD8 write sent)

OD8 writes: a program may hold a fan curve with more air than stock, zero RPM off, and a
lower GFX maximum while a command runs. Checked on the CPU only (`controltest`) and with
`gpucontrol check` against what 0.6.0 read on the card; nothing has been sent to a GPU.

- Same channel and owner rules as the power limit: `sudo gpucontrol arm` first, one
  program at a time, "alive" every 5 s, and the way back on release, close, 30 s of
  silence and after a wake. A power change and an OD8 change are never held together
  (the second one hears "busy").
- What can be asked, and nothing else: a fan curve of five points that gives at least the
  stock curve's air at every point (checked at the user's points and at the stock ones),
  starts at 30 C or below, rises, and reaches 100 % at 48 C or below (the 70 C target
  minus 22 C, the largest hotspot - edge gap measured at load, in case the curve reads
  the edge sensor); zero RPM off;
  GFX max from 1500 MHz up to stock. A curve is only taken while the watchdog has a
  PMLog copy at most 2 s old. Memory, voltage and power percent are never written; the
  GFX minimum is only sent at its stock value. Anything else is refused with the reason
  (`Od8Refused`, and `OD8WriteState` `LastCheck`), never clamped.
- Each change: fresh 0x9f + 0xa0, every check, then one 0xa1 built from the whole wanted
  state (all ten curve entries in every call; stock is the all-ten reset, zero RPM at
  stock and the GFX pair at stock), sent with the no-replay flag. Then both are read back:
  every sent entry must read as sent (GFX max may read up to 25 MHz lower, never higher),
  every other entry unchanged, and the driver's replay list (`PP_CNEscapeInput`) still
  empty. A call that fails or reads back wrong is followed at once by the stock call, and
  writing goes off until restart. Whenever writing goes off with a change possibly still on
  the card (for any reason), the stock call is tried up to 3 times, 500 ms apart, once;
  then nothing more is sent.
- A watchdog, once a second while a curve is held, from the kext's own PMLog copy:
  hotspot at the target + 5 C with the fan under 90 % for 5 s (the fan percent is RPM over
  the table's maximum, so full PWM can read under 100), or hotspot 85 C, or no readings
  for 10 s, and the stock call goes out and writing goes off until restart. It does not
  depend on `gpucontrol` staying alive, and stops once writing is off.
- Channel version 2 (new call `setOd8`, 13 scalars in, 2 out); a version 1 program hears
  "old channel", whatever counts it passes. New properties `OD8Write` and `OD8WriteState`; `gpucontrol status` shows the
  OD8 state.
- New commands `gpucontrol hold [fan C:%,...] [zerorpm off] [gfxmax MHz] -- <command>`
  and `gpucontrol check ...` (runs the kext's checks on the published OD8, sends nothing).
- GPU recovery: on this macOS the driver's only recovery (an engine reset in the
  accelerator) never tells PowerPlay, so an escape during it is a normal firmware message
  and the read-back still checks it. Not routed in this version.
- `controltest` runs 275 checks (was 217).

## GPU sensors 0.6.0 (not released; booted on an RX 6800 XT, 2026-11-19)

OD8 (the driver's overdrive data: fan curve, clock and power ranges), read only. Nothing is
sent to the power firmware and nothing is changed; checked on the CPU only (`controltest`).

- The worker sends two more escapes through `ppCWDDE`, both read-only in the driver
  (they copy its own OD8 data, no firmware message): 0x9f (each setting's feature bit,
  min, max and default) and 0xa0 (each setting's current value). It reads them 2 s after
  the framebuffer's first read of the power limit at boot, and again after each wake, once
  the wake wait and its margin are over and any way back is done. Never from a routed
  function or a program's thread.
- Both answers start with a count the caller presets, not a size; the driver clears
  count-sized memory before clamping it, so the kext always presets exactly 38 and the
  buffers have the exact sizes (928, 164). The header asks the driver not to keep the call
  for its replay after wake (the driver never keeps these two anyway). A sentinel where the driver always writes tells "asleep,
  nothing written" from data.
- Every 0x9f entry is checked against what the driver was read to do (the feature bit of
  each setting id, reserved words 0, min not above max); the first one that does not fit
  is published as `OddEntry`/`OddEscape`. A wrong size or an unknown answer stops the reads
  until restart. A refusal (0xE00002BC: OD8 off on this card, or the lock busy), "not
  initialized" or no data is tried 3 times, 1 s apart.
- An odd 0x9f still sends 0xa0, so the published numbers always come from one read.
- The first complete read after boot is kept as "stock" (`StockOdd` 1 when its defaults
  were not as expected); later reads say whether the defaults or the current values moved
  since boot. After a failed read the numbers stay those of the last complete one
  (`LastReadAgeS`).
- OD8 is read by the write path's worker, so it runs only where writing could: exactly
  one AMD GPU, an RX 6800 XT on `AMDRadeonX6000HWLibs`, every watcher routed. With
  `-gpuctloff`, on `AMDRadeonX6800HWLibs` (NootRX setups) or when the worker cannot start,
  `OD8State` says it is off (the reason is in `WriteState`).
- New properties `OD8State` and `OD8` (`Reads`, `Tries`, `LastResult`, `LastReadAgeS`, `Caps`,
  `NotAllowed`, `StockOdd`, `DefaultsMoved`, `CurrentMoved`, `FanCurveStock`, `FanCurve`, and `Settings` by name with
  `Feature`, `Min`, `Max`, `Stock`, `Current`). New command `gpucontrol od8` prints them.
- The framebuffer's first read of the power limit now always wakes the worker (before, only
  when the value was out of range).
- `controltest` runs 217 checks (was 186).

## GPU sensors 0.5.0 (not released; booted on an RX 6800 XT, 2026-11-19)

The first version that writes to the GPU. Booted and run on the test RX 6800 XT on
2026-11-19: `hold power 230` and `hold power 200` around a 60 s GPU load, each sent and
confirmed, and the start-up limit (240 W) came back at the end (sustained power 228.1 and
199.4 W, against 240.6 W in a 240 W run). Before that it was checked on the CPU: the
decisions in `controltest`, the kext's build, its imports against this kernel, and the bytes
of every driver function it routes or calls against this Mac's 26.7.3 kernel collection.

- One program at a time may LOWER the package power limit, from 200 W up to the limit the
  card started with, in 10 W steps. Anything else is refused, never clamped. The start-up
  limit itself means "go back": it is never a change.
- Writing starts closed at every boot. `sudo gpucontrol arm` opens it until restart (the
  caller must be root). It stays off for good with `-gpuctloff`, unless there is exactly one
  AMD GPU and it is an RX 6800 XT (73BF rev C1), on `AMDRadeonX6000HWLibs`, with every
  watcher of 0.4.0 routed and `ppCWDDE` starting as expected; it turns off until restart
  when a second PowerPlay object or hwmgr shows up, or the start-up limit read is outside
  200-300 W. Until that limit has been read, `arm` is refused (it does not wait).
- The only driver function called is `AtiPowerPlayServices::ppCWDDE`, with two escapes:
  0x2a (is the GPU up) before every 0x6e (set the package power limit). Each call runs on
  one kernel thread of the kext, never from a routed function and never from a program's
  thread. A program's `set` waits 5 s at most.
- Each 0x6e is confirmed by the watcher of `smu_11_0_7_set_power_limit` on the kext's own
  thread: exactly one send, of those watts, taken by the firmware. A change that is not
  confirmed sends the start-up limit once and turns writing off until restart. When 0x2a says
  the GPU is not up nothing is sent and the program hears "GPU asleep or not ready"; a 0x6e
  the driver could not send goes back and the program hears "busy". Changes are never retried.
- The start-up limit goes back when the program releases, closes or crashes, after 30 s
  without its "alive" (every 5 s), and after a wake that followed a change (2 s after the
  framebuffer has read the limit again, or after 10 + 2 s: the driver's own escapes wait
  until the framebuffer's wake work ends, and that read is its first step). Nothing is sent
  between sleep and wake.
- Sleep handshake: the driver's 0x6e path has no sleep check of its own, so the routed
  `ppSleep` (entered with no AMD lock held) marks the sleep under the kext's lock and waits,
  3 s at most, for a call of the kext already running; each call checks that mark and starts
  under the same lock. A call either ends before the sleep starts or is not made. A call
  that outlives 3 s is logged and the sleep goes on. Nothing is sent until `ppWake` has
  returned.
- A way back is tried 3 times, 500 ms apart, while the GPU is busy or not up; after that
  writing is off until restart. At power-off, restart or when the GPU goes away, nothing
  more is sent.
- `ppInitialize` is now routed always (still pass-through), to keep the PowerPlay object.
- New IOUserClient on `DrogaBoxGPUSensors` (channel version 1: status, arm, set, alive,
  release) and new properties `Write` and `WriteState`.
- New command `gpucontrol`: `status`, `arm`, and `hold power <W> -- <command>`, which holds
  the limit while the command runs and always releases (when it ends, on Ctrl-C, SIGTERM,
  SIGHUP; if `gpucontrol` itself is killed, the kext goes back on its own).
- `controltest` runs 186 checks (was 100); `tools/driver/ctlentries.py` also checks `ppCWDDE`.

## GPU sensors 0.4.0 (not released; booted on an RX 6800 XT, 2026-11-19)

- The power limit, watched only: the limit the framebuffer reads at boot and after each wake
  (`Phw_SwSmu_GetPowerLimit`; its first answer is the boot limit), every limit sent to the
  power firmware whoever sends it (`smu_11_0_7_set_power_limit`), and each sleep and wake
  (`AtiPowerPlayServices::ppSleep`, `ppWake`). Every call goes through unchanged and nothing
  is called or sent. Each function is routed on its own bytes, checked against 26.7.3.
- New properties `Power` and `PowerWatch`.

## GPU sensors 0.3.0 (not released; booted on an RX 6800 XT, 2026-11-19)

The first step of the GPU control, inside the same kext.

- With the boot argument `gpuprofile=0`, `2` or `16`, the kext sets `PP_WorkLoadPolicyMask`
  on the card right before the power management starts. macOS sets 16 (compute) on every
  Navi 21 and the driver then ignores the profile its own clients ask for; 0 gives that choice
  back to the driver (the video profile while video plays). Not booted with the argument yet.
- The kext watches the profile the driver's clients ask for and publishes it in
  `ProfileRequests`, unchanged.
- Only on an RX 6800 XT (73BF revision C1), and each function only when it starts as expected
  (`gpuprofile` needs both); `-gpuctloff` turns it off. New properties `Control`, `Profile`,
  `ProfileSet`, `ProfileRequests`; `gpusensors` shows the first two.
- The rules for the power limit to come (lower only, at least 200 W, one change every 2 s, put
  back after a sleep, on close and on a stalled app) are in `sensors/kext/control_logic.hpp` with
  100 checks in `sensors/tests/controltest.cpp`; the kext does not use them yet.

## GPU sensors 0.2.0 (not released; booted on an RX 6800 XT, 2026-11-18)

- The kext sets the driver's own setting `PP_EnableAllPMLogSensors` on each Navi 21 card,
  before the power management starts, so the driver keeps the readings it already takes
  and used to drop: memory temperature, the GFX and memory voltage-regulator temperatures,
  SOC and memory voltage, throttler status, and the SOC, video and fabric clocks. A value
  from the OpenCore DeviceProperties is left alone; `-gpusensnoall` keeps the driver's
  list. The new property `AllSensors` says what happened.
- Ids the driver marks filled but never writes are no longer published, in `Sensors` or in
  `PMLog`, so they cannot show up as 0.
- `gpusensors` shows the PCIe generation ("2 (PCIe 3.0)") and the `AllSensors` state.

## GPU sensors 0.1.0 (not released)

New, in `sensors/`. `GPUSensors.kext` publishes the readings Apple's AMD driver takes on a
Navi 21 card and does not show. On an RX 6800 XT with Tahoe 26.7.3 the driver fills 12
values, which add edge temperature, GFX voltage, memory activity and the PCIe link to what
macOS shows. It copies the driver's own table when the driver reads it (about once a second)
and never asks the card anything. `gpusensors` shows the readings, as a table, as JSON or
side by side with what macOS publishes. Booted on that Mac on 2026-11-18.

## VCNVTLoader 1.1.0 (not released)

The kext that lets the decoder plug-ins load without AMFIPass, now in `decode/loader/`.

- Only the library validation exception is left. The CoreMedia patch of 1.0.0 never ran and
  is gone.
- The list of allowed plug-in builds is written when the kext is built, from the plug-ins
  just built, `released-builds.txt` and any bundle named on the command line. 1.0.0 was built
  from a list kept by hand, which went stale.
- The AMFI function is only routed when its first instructions are the plain prologue read
  in 14.8.9, 15.8.2, 26.7.2 and 26.7.3; a function already routed by something else is left
  alone.
- The route is a long jump, so a kext loaded later can route the same function too. A short
  one, which 1.0.0 used, makes Lilu panic in that case.
- State and a counter of plug-ins let through: `ioreg -r -c VCNVTLoader -l`. `Status` and
  `StatusCode` come from one read, so they always agree.
- The bytes compared at the start of the two AMFI functions must be inside AMFI's image;
  Lilu only checks that the function address is.
- Runs on Sequoia and Tahoe only, like the decoders.
- 2026-11-18: first boot, RX 6800 XT, Tahoe 26.7.3, AMFIPass off: Safari decodes AV1 and VP9
  in hardware through the ad-hoc plug-ins.

## Decoders 0.3.0 (not released)

- Only AMD's accelerator is handed to the driver. With an Intel iGPU active, the decoders
  could pick Intel's accelerator, which AMD's driver refuses, and nothing decoded.
- Bounds and null checks in the AV1 and VP9 parsers, the driver sessions and the
  VideoToolbox glue, most of them by Izzy. Fixes undefined behaviour (a left shift of a
  negative value) in the AV1 global motion parameters.
- AV1: a refused sample no longer leaves a half-read frame that a later tile group could
  complete and send to the GPU, and a refused header no longer changes the reference
  state. Tile groups must follow each other and empty tiles are refused.
- AV1: every reference of an inter frame must hold a decoded picture, and frames larger
  than the session are refused, as VP9 already did.
- VP9: the debugger-only path to the driver now also needs the dry-run marker.
- The accelerator taken from IOKit is released when a session ends.
- The parsers read valid streams exactly as 0.2 did (checked with the conformance streams).
- The debug memory dump helpers are no longer compiled into the bundles.
- Builds are reproducible and hold no path of the build machine.
- 2026-11-17: installed on the test machine (RX 6800 XT, Tahoe 26.7.3).

## Decoders 0.2

Installed on the test machine since 2026-11-11 (RX 6800 XT, Tahoe 26.7.3).

## Installers (not released)

- `install/decoders.sh check` no longer asks for AMFIPass. It finds what lets the plug-ins
  into Safari on this Mac (AMFIPass, VCNVTLoader, an own certificate authority, or AMFI
  switched off) and, for the two that depend on the exact plug-ins, asks macOS whether it
  would load them, with the new `lvprobe`, which loads nothing.
- An AMFIPass that is loaded but switched off by `-amfipassoff` or `-liluoff` no longer counts
  as running.
- `amfi_get_out_of_my_way=0` no longer counts as AMFI switched off.
- New `install/loader.sh`: puts VCNVTLoader on the OpenCore EFI and takes it off again,
  with no file to edit by hand. It finds the EFI OpenCore started from, checks everything
  before the first change (the kext lists the plug-ins, Lilu 1.7.0 or newer and enabled,
  room on the partition), copies the kext, adds its entry after Lilu with a backup of
  `config.plist`, and checks the result. `check` ends in one line: working, installed and
  waiting for a reboot, ready, or what is in the way.
- The editor of OpenCore's `config.plist` (`install/ocentry.c`) is now shared by the
  encoding fix and the loader kext. The encoding fix's own tests give the same results.
- What the three scripts had in common is in `install/common.zsh`.
- New `install/sensors.sh` for the GPU sensors kext. Putting a kext on the EFI and taking it
  off is now one piece of code, `install/efikext.zsh`, used by `loader.sh` and `sensors.sh`;
  the config editor is `kextentry <kext>`, which knows both kexts. The sensors installer
  also checks for a Navi 21 card and that this Mac's driver function starts as the kext
  expects.

## Repository

- 2026-11-17: the decoders and the encoding fix move into this repository, with pinned
  dependencies, one formatting style, a cleanliness check and a test suite that needs no
  GPU. The imported code was checked against the copies in use before any change.
- 2026-11-18: a fresh clone builds and passes every test (`tools/bootstrap.sh`,
  `./build.sh`, `tests/run.sh --quick`). `tools/kextlinks.sh` checks, without loading
  anything, that every symbol the kexts import exists in the running kernel or in Lilu.
  `tools/driver/kcfunc.py` reads the first bytes of any function of a kext in a kernel
  collection; `amficheck.py` now uses it. `.github/workflows/ci.yml` runs the same from a
  clean clone on GitHub's macOS 26 Intel runner (not run yet: the repository has no
  remote).
- Checks that could pass when the thing checked was broken: the "no path of this machine"
  checks passed when `strings` failed (`strings | grep || true`), the build-twice checks
  compared two empty hashes when the read failed (`local x=$(...)` always has status 0), and
  `tools/kextlinks.sh` passed with no kext named or when `nm` failed. All fixed. The encoding
  fix's binaries now get the path check too, and a run that skipped checks says which ones
  instead of "all tests passed".
- `tools/package.sh` refuses a tree with uncommitted changes before it builds, leaves out
  `install/check_lists.sh` (it needs the decoders' sources), and refuses binaries that hold a
  path of this machine (a `DEBUG=1` build packaged with `--no-build`).
- `decode/build.sh` and `encode/build.sh` assemble each bundle and the encoder package under
  another name and put them in place only when everything worked, so a failed build no longer
  leaves half a bundle. `sensors/build.sh` checks for the kext SDK before building anything.
  The encoder's `SHA256SUMS` is sorted the same everywhere (`LC_ALL=C`).
- Tests that let a bug through: `plugintest` passed with a plug-in that never released the
  pictures it emitted (now it checks the stand-in picture's count at the end; checked by
  removing that release, which it now catches). The loader install test ignored the exit
  status of `check --json` and did not see an empty folder left by a refusal. The encoder's
  EFI test accepted a refusal that exited 0 and any error code where `install/encoder.sh`
  needs 3. `wide_test` runs under the sanitizers like the other test programs, and
  `parsedigest --mutate` no longer divides by zero on a file with no frame.
