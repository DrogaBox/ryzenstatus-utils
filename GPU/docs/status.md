# What has been tested, and what has not

Each line says who ran what, on which card and macOS build. "Static" means checked without
running on a GPU: compared in a disassembler, run on the CPU, or tested with files.

## Decoders

| Check | Result | Version | Where |
|---|---|---|---|
| AV1 conformance streams decoded bit for bit (43 clips, portrait sizes up to 2160x3840) | pass | 0.2 | RX 6800 XT, Tahoe 26.7.3 |
| VP9 conformance streams decoded bit for bit (18 clips) | pass | 0.2 | RX 6800 XT, Tahoe 26.7.3 |
| VP9 `vp90-2-05-resize` (changes size: frames 4 to 6 are 282x173 inter frames predicted from 352x288 references) | all 10 frames match libvpx's own reference (`vp90-2-05-resize.ivf.md5`, listed in libvpx's `test/test-data.sha1`). FFmpeg's FATE reference differs on frames 4 to 6 because that test scales every frame to 352x288 before hashing (`-s 352x288` in `tests/fate/vpx.mak`); it was taken for a decoder fault from 2026-11-06 until 2026-11-18 | pass | 0.1 to 0.3.2 | RX 6800 XT, Tahoe 26.7.3 |
| YouTube 4K60 AV1 in Safari and Chrome | plays, 6 frames dropped of 2509 | 0.1 | RX 6800 XT, Tahoe 26.7.1 |
| Daily use, Safari and Chrome | no decoder errors in the system log over three days | 0.2 | RX 6800 XT, Tahoe 26.7.3 |
| AV1 vectors and playback | pass | 0.1 | RX 6900 XT, Sequoia 15.8.2 (Izzy) |
| VP9 check clip (640x360, 30 frames) | 0 mismatches | 0.2 | RX 6900 XT, Sequoia 15.8.2 (Izzy) |
| Driver of 15.8.3 and 26.7.3 | same binary (same UUID) as 15.8.2 and 26.7.2 | static | |
| Driver of 26.7.4 (25G422) | new UUID `F7D8F5849EC139DB857C769697294957`, read from the installer's cryptex (`rawpatch`) before updating: all 2760 functions identical to 26.7.3 (`dscdiff.py diff`), every section identical except one Apple build path in `__cstring`; listed as `untested-on-gpu` | static | macOS 26.7.4 RC, 2026-11-24 |
| Driver of 26.7.4 final (25G429) | new UUID `888CDD0AD9483FA094F446D6B4CB01CA`, read from the installer's cryptex (`rawpatch`) before updating: all 2760 functions identical to 25G422 and 26.7.3 (`dscdiff.py diff`); listed as `untested-on-gpu`, and as tested for AV1 and VP9 since the runs below | static | macOS 26.7.4 final, 2026-12-14 |
| Driver of 15.8.4 (24H326) and 15.8.5 (24H350) | one binary, new UUID `942B1F75A90A3C92A5B6FA125FBB6AB4`, read from the installers' cryptexes before anybody updated: all 2760 functions identical to 15.8.3 (`dscdiff.py diff`), only a build path differs; listed as `untested-on-gpu` | static | 2026-12-25 |
| Driver of 26.7.5 (25G450) and of 14.8.10 (23J643) | the same binaries as 26.7.4 final and 14.8.9 (same UUIDs) | static | 2026-12-25 |
| YouTube 4K60 AV1 in Safari on 26.7.5 (25G450), the installed decoders | plays on the card; 3 frames dropped of 2669 | 0.3.17 | RX 6800 XT, Tahoe 26.7.5, 2026-12-26 |
| 21 of the libaom and libvpx vectors below that come with an MD5 list (10 AV1, 11 VP9), the installed decoders, hardware required | 19 bit-exact, 2 VP9 refused (yuv440 and an svc stream) | 0.3.18, loader 1.1.7 | RX 6800 XT, Tahoe 26.7.5 (25G450), 2026-12-26 |
| libaom and libvpx test vectors (`tools/diag/fetch_vectors.sh`: 244 AV1 and 318 VP9 streams, each with the per-frame MD5 list its project publishes), the installed 0.3.13 through VideoToolbox with hardware required | AV1 237 bit-exact, 5 wrong (the spatial-layer `svc` streams), 2 refused (monochrome); VP9 285 bit-exact, 19 wrong (every stream that starts small and grows), 13 refused (profile 1 and 3, 12-bit, a width over the limit, references more than 2x smaller), `vp90-2-15-fuzz-flicker` differs (damaged on purpose); no hang | 0.3.13 | RX 6800 XT, Tahoe 26.7.4 (25G429), 2026-12-18 |
| The same vectors, 0.3.14 built and loaded in the test process only (`tools/diag/decode.py --built`) | AV1 242 of 244 bit-exact, 2 refused (monochrome); VP9 304 of 318 bit-exact, the same 13 refused and `fuzz-flicker`; no hang | 0.3.14 | RX 6800 XT, Tahoe 26.7.4 (25G429), 2026-12-18 |
| Parser reads the public test streams as 0.2 did | identical digests | 0.3.0 | static, `tests/run.sh` |
| Parser on damaged input, under sanitizers | no finding in 14100 damaged copies of 47 local streams, and 4500 of the 15 public ones in `tests/run.sh` | 0.3.0 | static |
| Only AMD's accelerator is taken | rule tested; on a Mac with no iGPU the choice is the same as 0.2 | 0.3.0 | static, RX 6800 XT |
| Installed in the system and decoded through VideoToolbox (no test loading): 8 AV1 conformance vectors, 32 AV1 clips at portrait and odd sizes up to 2160x3840, 4 VP9 clips | 0 mismatches, 0 errors, hardware decoder in use, no GPU error in the log | 0.3.0 | RX 6800 XT, Tahoe 26.7.3, 2026-11-17 |
| Plug-ins' VideoToolbox side with a stand-in decoder: frames emitted, calls from inside the output callback, invalidate, second start, other codec's format | pass | 0.3.1 | static, `tests/run.sh` |
| A refused VP9 header leaves the parser's state as it was | pass | 0.3.1 | static, `tests/run.sh` |
| The wait for each decode command: done, still running, driver error, odd status, and the one-second limit, against a made-up driver | pass | 0.3.2 | static, `tests/run.sh` (waittest) |
| 0.3.2 in a test process (`decode_ivf`, `decode_vp9`, nothing installed): 8 AV1 conformance vectors and three 4K AV1 clips, 16 VP9 conformance clips | 0 mismatches (`05-resize` against libvpx's reference, see above); firmware result 0 on every AV1 frame checked (4K, film grain, 10-bit) | 0.3.2 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| 0.3.2 against 0.3.1, same clips, no pixels read | AV1 4K 121.6 against 123.3 fps and 111.4 against 112.3 fps; VP9 4K 151.7 against 152.6 frames/s (p50 6.04 against 6.00 ms): within about 1 % | 0.3.2 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| Each decoder session against a made-up driver (both codecs): accelerator, driver, pool and context released once, in Apple's order (context, pool, driver, accelerator), also after a failed CreateDriver, pool allocation or CreateContexts; a pool never allocated is never freed; a driver without `AVD_DestroyAVDAccelerator`; a pool with a missing buffer; a failed accelerator create that leaves its result set; a command that never finishes, a failed `QueryAVDCommandStatus` and a failed `ScheduleAVDCommands` are device failures that stop the session; after the first two the session is closed on the background queue, not on the caller's thread | pass | 0.3.3 | static, `tests/run.sh` (sessiontest) |
| Plug-ins: a device failure is reported as `kVTVideoDecoderMalfunctionErr`, bad data as `kVTVideoDecoderBadDataErr`, no memory as `kVTAllocationFailedErr`; no format accepted after a failed start, a device failure or invalidate; `canAcceptFormatDescription` does not wait for a running decode; a start that invalidate overtakes closes its new session | pass | 0.3.3 | static, `tests/run.sh` (plugintest) |
| 0.3.2 installed (`install/loader.sh` with the EFI found automatically, `install/decoders.sh`), rebooted: YouTube 3840x2160 @ 60 in Chrome, AV1 and VP9 | `install/check.sh` working; both at 60 fps with 0 frames dropped over 20 s; 14 jumps back and forth, one of them dropped 31 frames (the first jump to a part not loaded yet; the same jump three more times dropped none); every `stats` line said "firmware errors 0" (51 lines); video clock back to 0 after closing, no GPU error, no crash report | 0.3.2 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| Driver of 15.8.2 and 15.8.3 (one binary, `5D90FED3BCBF34759F4B8FC00026D3AB`) against 26.7.3's, for the MPEG-2, VC-1 and MPEG-4 decoders | 288 of the 318 decode functions are identical, `UvdCommand::buildUvdCommand`, `VADecoder::Init` and the AV1 `CalculateDPBSize` among them; the changed ones on the path of these decoders (`AvdVAContext::DecodePicture`, `SetDecodeFeedbackFields`, `CalculateMessageBufferSize`, the session create and destroy) read the same offsets and write the same values; same virtual tables and the same video engine firmware. Listed as `untested-on-gpu`: a user reports the three codecs decoding in hardware on an RX 6900 XT (`0x73BF` rev C0) with 15.8.3, with his own build of the decoders; this build has not run there. 14.8.9 does differ and stays off | 0.3.16 | static, 2026-12-22 |
| Machine with an Intel iGPU active | the cause was confirmed on a user's iMac19,1 (UHD 630 listed first); decoding with 0.3.0 not run there | | |
| Installed with `install/decoders.sh`, loader kext rebuilt for the new plug-ins, rebooted | `install/check.sh` says working; the plug-ins on the system volume are 0.3.1 | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| 4K AV1 in Safari | plays in hardware | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| YouTube 3840x2160 @ 60 AV1 in Chrome | 3 frames dropped of 1245; ten jumps back and forth, playback resumed after each with no frame dropped around them | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| YouTube 3840x2160 @ 60 VP9 in Chrome (AV1 hidden from the page so it falls back to VP9) | 0 frames dropped of 2191, decode about 8 ms a frame, decoder process about 3 % of one core | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| Two tabs at once: two 4K60 AV1 videos, and two 3840x2160 VP9 files | each tab its own session, both at full rate, 0 frames dropped | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| Closing a tab while it plays (AV1 and VP9) | the other tab keeps playing; after the last one the video engine's clock goes back to 0; no decoder error line, no GPU error, no crash report | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| 3840x2160 VP9 files in Chrome, eight jumps back and forth | playback resumed after each, 0 frames dropped of 1426 | 0.3.1 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| 0.3.11 and loader 1.1.0 installed with `sudo install/install.sh`, one reboot; YouTube 3840x2160 VP9 8-bit ~60 fps and 1280x720 AV1 in Safari, about 3.3 minutes (user report, issue #184) | `install/check.sh` working; `VTIsHardwareDecodeSupported` true for `av01`, and for `vp09` after `VTRegisterSupplementalVideoDecoderIfAvailable`; 86 `stats` windows (~10300 frames), decode avg 6.5 ms, firmware errors 0 in every window; 14 frames over the frame time in 9 windows; AV1 decode avg ~2.1 ms; WebContent ~9 % and WebKit GPU ~2.5 % CPU; no GPU hang, no panic. Not tried there: 10-bit, Chrome, longer runs, sleep with a video open | 0.3.11 | RX 6900 XT (`0x73BF`), Ryzen 9 7950X3D, MacPro7,1, Tahoe 26.7.3, no AMFIPass, 2026-12-06 |

The jumps and tab checks ran in Chrome, which loads the plug-ins in `VTDecoderXPCService`;
Safari can also run them inside `com.apple.WebKit.GPU`. The plug-in code is the same in both.

Not tested at all: 0.3.3 on any GPU (its release of the accelerator, the new teardown
order, the background close of a stuck session and the new error codes are checked only
against a made-up driver; `AVD_DestroyAVDAccelerator` is the same code in the 25G342 driver
and in Sequoia's, 15.8.2 and 15.8.3); 0.3.2 in Safari; the one-second limit on a real stuck command; 0.3.0 to
0.3.3 on any card other than the RX 6800 XT; Sonoma; any card other than the two above; a
Chrome stall reported by a user on Sequoia 15.8.3 (videos that sometimes do not start until
Chrome restarts; a log was asked for). 0.3.3 fixes the most likely cause found in the code
(every session left its accelerator, three IOKit connections, open until the process
ended); that this was the user's problem is not shown.

0.3.11, which carries 0.3.3's changes, has since run on an RX 6900 XT on Tahoe 26.7.3 in a
user's report (the last row of the table); the paragraph above is otherwise unchanged.

## GPU sensors

| Check | Result |
|---|---|
| What each value of the driver's PMLog is | Read in the driver (the filler, its printer and the reader behind PerformanceStatistics); they agree with AMD's ADL_PMLOG numbering |
| First bytes of the routed function, AMDRadeonX6000HWLibs and AMDRadeonX6800HWLibs, 15.8.2 to 15.8.5, 26.7.2 to 26.7.5 and this Mac | Identical, accepted |
| Imports of the kext | All found in this kernel or in Lilu |
| Booted, RX 6800 XT, Tahoe 26.7.3, 2026-11-18 | Loaded from OpenCore on the first boot, active, about one reading a second at idle. The driver fills 12 of the table's values (ids 1, 2, 8, 14, 15, 19, 20, 21, 23, 27, 40, 41); memory and VR temperatures, SOC and memory voltages, throttler status and the video and fabric clocks come back empty |
| Against PerformanceStatistics | The same values for memory clock, fan, board power and hotspot; PCIe generation 3 and 8 lanes, the same as the root port's link |
| 0.2.0: the driver's setting PP_EnableAllPMLogSensors | Read in the driver: one use, at the start of the power management, through a registry callback that reads the GPU device's properties; the values it adds are already read every second. Booted 2026-11-18 on the RX 6800 XT: the GPU device shows the setting at 1 and the driver fills all 26 published ids; memory VR 0 and 1 temperatures read 0 on that card. Video clocks: 0 at idle, 362/316 MHz while a video plays (2026-11-18) |
| 0.9.5: per-card start-up power window and absolute ceiling (RX 6800, 6800 XT, 6900 XT, XTXH, 6950 XT, RX 6600, 6600 XT, 6650 XT and other Navi 23), and `-gpumpt` for a modified table | `controltest` host tests cover every window and ceiling; no card run | 0.9.5 | static |
| 0.9.5: RX 6800 (73BF rev C3), RX 6900 XT XTXH (73AF), RX 6950 XT (73A5) and Navi 23 (73E0-73EF, 73FF) read-only; writes never open | `controltest` host tests; the app shows the kext's reason; no card run. Write-path code compared in IDA: X6000 and X6800 use different struct offsets, 14.8.9 is stripped | 0.9.5 | static |
| 0.9.5: `gpucontrol` marks a held power limit above stock as `(raised)` and below as `(lowered)` | built and source check; no card run | 0.9.5 | static |
| 0.9.6: `gpuprofile=1` (3D full screen) and `4` (video) | Read in the driver: `PhwNavi21_Initialize` keeps `PP_WorkLoadPolicyMask`, `Phw_SwSmu_WorkLoadPolicyManager` puts it in place of the clients' mask and `smu_11_0_7_set_workload_policy` sends it one bit up, so 1 and 4 become the firmware's bits 1 and 3, the ones Linux names full screen 3D and video for this chip (`smu11_driver_if_sienna_cichlid.h`); the driver's own log names them FULLSCREEN3D_WORKLOAD and VIDEO_WORKLOAD. The same code in 15.8.2, 15.8.3, 26.7.3 and 26.7.4, in both libraries. `controltest` host tests. On an RX 6800 XT (Tahoe, 2026-11-06) a test kext set 4: the firmware message carried 8 (the video bit), no GPU reset, no measurable gain in decoding; 1 has not run on a card here | 0.9.6 | static, except 4 with the test kext |
| 0.9.6: `PP_EnableAllPMLogSensors` on Navi 23 (RX 6600, 6600 XT, 6650 XT, Pro W6600) as well as Navi 21 | Read in the driver: one use of the setting, in `Phw_CommPMLog_Initialize`, which only adds ids to the chip's list; Navi 23 (SMU 11.0.12) fills the table with `smu_11_0_11_query_pm_log`, the same ids at the same places as Navi 21, from the layout Linux uses for the firmware Apple ships (0x3B2400, `SmuMetrics_V2`); no message to the firmware and no write is added, the SOC and memory voltages are two register reads. The same in 15.8.2, 15.8.3, 26.7.3 and 26.7.4, in `AMDRadeonX6000HWLibs` and `AMDRadeonX6810HWLibs`. Left out as no reading of the card: the second video engine's clocks on Navi 23 (it has one) and a voltage of 1550 mV or more (the regulator's code 0). `pmlogtest` host tests; no card run. A Navi 23 on `AMDRadeonX6810HWLibs` (NootRX, or `@0,name` set to `ATY,Henbury`) gets no readings: the kext does not follow that library | 0.9.6 | static |
| 0.9.6: Navi 22 (RX 6700, 6700 XT, 6750 XT) left out of `PP_EnableAllPMLogSensors` | Apple's driver has no id and no power firmware for it. Under NootRX it loads `AMDRadeonX6810HWLibs`, which the kext does not follow, so the setting would never be made; and SMU 11.0.11 is given Navi 21's filler there, which reads the PCIe speed and lanes two bytes after the place Linux has them for this chip | 0.9.6 | static |
| 0.10.0: a power limit and a fan, clock or voltage change held together, one way back for both | `holdtest` runs the kext's own control code against a model of the card, its driver and a sleep (10503 checks); `tooltest` runs `gpucontrol hold` against a pretend kext. Whether the power firmware forgets a limit when the OD8 table is written is not known, so the kext sends the limit again after each one. On an RX 6800 XT (Tahoe 26.7.4, 2026-12-23) the kext reads the card and holds the app's undervolt and fan settings; the two kinds together have not run on a card | 0.10.0 | one kind on a card, both together static |
| 0.10.0: the way back when a call fails, when writing goes off, when the driver starts again and at power off | `holdtest`; each fix has checks that fail without it. That the kext hears of a power off before the GPU's driver was read in xnu (`IOPMrootDomain::handlePlatformHaltRestart`). On the same card and day a sleep of half a minute ended the app's undervolt with one way back, and the app put it on again after the wake; the failing calls have not happened on a card | 0.10.0 | the sleep on a card, the rest static |
| 0.10.1: an OD8 state never has more power than the limit held with it: both back before a sleep, the lower limit kept while OD8 is not back | `holdtest` (14824 checks): the card model knows what is held only from what the programs asked and were answered, and looks at the card after every change, on an RX 6800 XT and on an RX 6900 XT with other limits; the 0.10.0 code fails there. `controltest` goes through every way back with a start-up limit of 80 to 360 W. That the kext hears of a sleep before any driver is told, and that the sleep waits for its handler, was read in xnu 12377.121.6 (`IOService::OurChangeTellPriorityClientsPowerDown`, `pmTellClientWithResponse`); if the display side sleeps before that message, the start of the driver's own sleep does the same work. Not seen on a card | 0.10.1 | static |
| 0.10.2: the same when the driver sends a limit of its own above the held one: the held one goes out again, four times a second when the driver insists (0.10.3; 0.10.2 took both back). A lower one of the driver is never sent over | `holdtest` (18612 checks): the driver's limits after every single step of the kext, before, during and after its own calls, and in 400 more random runs; the 0.10.1 code fails there. Who sends limits in the driver was read in `AMDRadeonX6000HWLibs` (escape 0x6e, `setPowerTuneLimit`, a new start, a change of power source); `setPowerTuneLimit` does not take the PowerPlay lock, so its limit may overtake the kext's, and a test does that. No Mac has been seen sending one while something was held. Not seen on a card | 0.10.2 | static |
| 0.10.3 loaded at a start with a held limit and an undervolt | readings arrive, the 240 W limit and the undervolt are back after the start, writing stays on | 0.10.3 | RX 6800 XT, Tahoe 26.7.5 (25G450), 2026-12-26 |

## VCNJpeg

| Check | Result | Version | Where |
|---|---|---|---|
| The functions VCNJpeg uses (47 of `AMDRadeonX6000HWLibs`, 5 of `AMDRadeonX6000`) and the one VCNEncodeFloor uses in both HWLibs, compared whole in 14.8.9 (23J631), 14.8.10 (23J643), 15.8.2 (24H232), 15.8.3 (24H241), 15.8.4 (24H326), 15.8.5 (24H350), 26.7.3 (25G342), 26.7.4 (25G422, 25G429) and 26.7.5 (25G450) | the same code in all ten, found by symbol and by code alone; three functions of `AMDRadeonX6000` have another shape in 14.8.9 and 14.8.10 that does the same (`kextcheck/check_build`) | 1.0.4, encoding fix 1.5.7 | static |
| JPEG kext on a card | one product test on RX 6800 XT, Tahoe 26.7.3 (1.0.2 code); no other build or card run | 1.0.2 | RX 6800 XT, Tahoe 26.7.3 |

## Encoding fix

| Check | Result | Version | Where |
|---|---|---|---|
| OBS HEVC 3840x2160 @ 60 | 55 % repeated frames before, 0.3 % after | 1.0.1 | RX 6800 XT, Tahoe 26.7.3 |
| OBS HEVC 3840x4320 @ 30 and 5120x2160 @ 30 | real time, no repeated frames, no GPU errors | 1.0.1 | RX 6800 XT, Tahoe 26.7.3 |
| Kext loaded from the EFI at every boot | yes (built as 1.2.0 it is byte-identical to the kext in use) | 1.2.0 | RX 6800 XT, Tahoe 26.7.3 |
| Service | installed and running | 1.2.2 | RX 6800 XT, Tahoe 26.7.3 |
| Service reopens its log after a rotation | the line after a rename goes to a new file | 1.2.3 | run as a user process, not installed |
| Test script (preset, floor, wide) | 4K60 at 104 fps, 3840x4320 p50 19.6 ms, 5120x2160 at 72 fps | 1.2.1 | RX 6900 XT, Sequoia 15.8.3, reported by a user |
| Wide patch run on the CPU at the call site of each validated build (14.8.9/14.8.10, 15.8.2/15.8.3, 15.8.4/15.8.5, 26.7.3 to 26.7.5), widths up to 16384 | pass | 1.2.3 | static, `encode/tests` |
| OpenCore config editing (23 cases) | pass | 1.2.3 | static |
| `install/encoder.sh install --efi` as root, then a reboot | kext 1.2.3 loaded from the EFI, service 1.2.3 running and patching each new encoder | 1.2.3 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| Test script (preset, floor) | 4K60 at 101.6 fps, 3840x4320 p50 21.7 ms, 0 errors, no GPU messages | 1.2.3 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| The same while Safari decodes a 4K AV1 video | 4K60 at 72.7 fps, 3840x4320 p50 26.5 ms: decoding and encoding share the video engine, so measure with nothing else playing | 1.2.3 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| Kext sets the floor only on chips whose clock levels were read: Navi 21 (0x73A0 to 0x73AF, 0x73BF) and Navi 23 (0x73E0 to 0x73EF, 0x73FF); others off | booted on Navi 21: "active: encode"; `floor_test` passes on 20 device-ids; Navi 23 levels from two published RX 6600 XT tables, not run on a card | 1.2.4 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| `install/encoder.sh install --efi auto` as root, then a reboot; the package's `test.sh` | kext 1.2.4 and service 1.2.4 (unchanged since 1.2.3 except its version) loaded; test 1 (preset, HEVC 4K, 300 frames) 102.1 fps; test 2 (floor, 3840x4320, 60 CPU-filled frames) p50 21.3 ms; no GPU messages from the kernel. The kext's own "GPUs:" log line was not found in the unified log | 1.2.4 | RX 6800 XT, Tahoe 26.7.3, 2026-11-18 |
| cc, decoder part: Continuity Camera with a real iPhone camera (VCNEncodeFix 1.3.0 upstream, same sites) | "Created HW video decoder", HEVC 1920x1088 decoded in 5 to 9 ms a frame | 1.3.0 | RX 6900 XT, Sequoia 15.8.2, reported by a user, 2026-11-22 |
| cc, encoder part: `encode/tests/ftenc_test.c` (FaceTime's encoder session, usage 42, hardware required, in a test process) | before: H.264 reported unsupported, session -18 ("No bridgeOS device available"); after: H.264 supported, "Created video encoder with usage 42 on macOS", 30 frames | 1.3.0 | RX 6800 XT, Tahoe 26.7.3, MacPro7,1 SMBIOS, 2026-11-24 |
| cc sites on the CPU and in each validated VideoProcessing (15.8.2, 26.7.2/26.7.3) | pass | 1.3.0 | static, `encode/tests/cc_test.c` |
| llrc sites on the CPU and in the shared caches for 14.8.9, 14.8.10, 15.8.2 to 15.8.5, 26.7.3, 26.7.4 (25G422, 25G429) and 26.7.5 | pass | 1.5.2 | static, `encode/tests/llrc_test.c`; run on a GPU only on 26.7.3 |
| Clock floor packets, selector 258, thermal guard, watcher and Navi 21/23 tables with a mock transport | pass | 1.5.3 | static, `encode/tests/clock_floor_test.c`; never sent to a GPU |
| Public VideoToolbox encoder controls probe (temporal layers, QP map, reference buffers) | private keys -12900, one temporal layer | 1.5.3 | RX 6800 XT, Tahoe 26.7.4 25G429 |
| HEVC intra refresh control (`--encode-controls`), 300 frames 1080p | one IDR, no later IDR; output changes with mode/offset/region; switch-off byte-identical | 1.5.4 | RX 6800 XT, Tahoe 26.7.4 25G429; unit test covers 5 plug-in builds |
| widedec (`--widedec`, off by default): HEVC decode wider than 4096 | both sites found once and undone byte for byte in the drivers of 15.8.2, 15.8.3, 26.7.3, 26.7.4 25G422 and 25G429; Apple's own buffer size function run on the CPU before and after; the service's code run on two processes of the test. On an RX 6800 XT (26.7.4 25G429) 24 pictures of each size from 4104x2304 to 8192x4320, 8 and 10 bits, equal to FFmpeg's, no GPU restart: `encode/tests/widedec_gpu.sh` | 1.5.6 | static, `encode/tests/widedec_test.c` and `widedec_proc_test.c` |
| The kext starts a hung video engine again, on by default (`-vcnrecoveroff`) | on a made-up engine, with Apple's own functions of 26.7.3 (`AMDHWEngine::reset`, `TtlRtsResetEngine`, start, stop, ring, submit and the last step of a video job, in both HWLibs): the hang of 2026-12-23 goes on for ever with Apple's driver alone and is over after one reset with the kext, the other programs' frames run once and the culprit's do not, and an engine that does not come back or hangs again and again is switched off, with every later job over at once. The 39 functions it relies on have the same code in all six builds, except some of `AMDRadeonX6000`, which have two or more shapes that do the same (`kextcheck/check_build`). Never seen on a real hang | 1.5.7 | static, `encode/tests/recover_test.cpp` |
| The kext turns the video engine on and off without leaving it half way, on by default (`-vcnpoweroff`) | on a made-up engine, with Apple's own functions of 26.7.3 in both HWLibs: with Apple's driver alone, a player that closes under an encoder and then three encoders give the two waits of 5 s and the registers of the first report of 2026-12-23; with the kext nothing waits and every job runs once, also after ten thousand random opens and closes, with an engine that does not turn off and with one that does not give the pause. The functions it uses have the same code in all six builds. Never run on a card | 1.5.8 | static, `encode/tests/recover_test.cpp` |
| AV1/VP9 HDR metadata, CleanAperture and PAR host tests; libaom/libvpx vectors | pass; AV1 242/244, VP9 304/318 bit-exact | 0.3.14 | CPU tests; RX 6800 XT, 25G429 |

Not tested: a real hang of the video engine; a FaceTime call with cc; the service writing cc into a running avconferenced; the uninstall scripts as root; Sonoma 14.8.9 and Sequoia 15.8.2 on a GPU; RX 6800 and RX
6900 XT with Apple's X6000 library; the `balance` and `quality` presets; power use while
encoding.

## Install options

| Option | State |
|---|---|
| With AMFIPass or `amfi_get_out_of_my_way=0x1` (the bundles are ad-hoc signed) | what the public installer has always done |
| Bundles signed with an own certificate authority and a kext that makes macOS trust it, AMFIPass loaded | runs on the test machine, Tahoe 26.7.3 |
| The same with AMFIPass switched off (`-amfipassoff`) | one boot, 2026-11-18, RX 6800 XT, Tahoe 26.7.3: Safari played VP9 at 3840x2160 and a WebKit test page played AV1 at 3840x2160, both in hardware inside `com.apple.WebKit.GPU`; the encoding fix service kept running; no signature refusal in the log |
| Ad-hoc bundles with nothing else (no AMFIPass, no kext) | refused, as expected: an ad-hoc library is not mapped into a program with library validation (measured with a test program, same boot) |
| Ad-hoc bundles with the loader kext 1.1.0, no AMFIPass | one boot, 2026-11-18, RX 6800 XT, Tahoe 26.7.3: kext active; Safari played YouTube AV1 and VP9 at 3840x2160 in hardware (plug-ins mapped in `VTDecoderXPCService` and `com.apple.WebKit.GPU`); the kext's counter went up with each load; an unlisted ad-hoc library stayed refused. Entry check passes on the AMFI of 14.8.9, 15.8.2, 26.7.2 and 26.7.3. Not tried on Sequoia |
| The installers in that mode (`-amfipassoff`, loader needed) | 2026-11-18, Tahoe 26.7.3: decoders 0.3.2 and the loader installed with `install/loader.sh` and `install/decoders.sh`, rebooted; `install/check.sh` says "Overall: working", the loader "Needed on this Mac: yes" and active (94 plug-in loads let through since that boot); `install/install.sh plan` finds nothing left to install. Not tried from a Mac that never had AMFIPass |
| The encoding fix service, ad-hoc signed, without AMFIPass | 2026-11-18, RX 6800 XT, Tahoe 26.7.3, boot with `-amfipassoff` (AMFIPass loaded but off, AMFI on): the 1.2.4 service installed by `install/encoder.sh` is ad-hoc signed with no entitlements and runs as a LaunchDaemon; it patched each encoder (preset and wide active) and `test.sh` gave 102 fps and p50 21.3 ms. Needs SIP's Debugging Restrictions off, as always |

Putting the loader kext on the EFI: `install/loader.sh` (2026-11-18). Tried on made-up EFI
folders (tests/loader_install.sh) and on a copy of the test machine's EFI, then run for real
on the test machine's EFI partition (`install/loader.sh install --efi diskNsM`, followed by
`install/decoders.sh install` and `install/encoder.sh install --efi diskNsM`, 2026-11-18):
the kexts on the partition matched the package, the config passed its checks, and after the reboot
VCNVTLoader 1.1.0 and VCNEncodeFloor 1.2.3 loaded from it. Not run on a Mac whose EFI is on
another disk.
