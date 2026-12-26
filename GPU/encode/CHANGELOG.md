# Changelog

## 1.5.9: macOS 15.8.4, 15.8.5, 14.8.10 and 26.7.5

The service patches Apple's files only when it knows them, and in 15.8.4 (24H326) and 15.8.5 (24H350) it knew none of the ones it touches, so every part would have stayed off after that update. The two versions share the same files. Their code was compared with 15.8.3: the encoder, the video driver and VideoToolbox have the same instructions, and in VideoProcessing one function changed, away from everything the service uses. All eight parts find their place there now: preset, wide, async, cc, hevc10, llrc, widedec and encode-controls.

26.7.5 (25G450) brings the same four files as 26.7.4, and everything worked already except `--llrc`. macOS keeps these libraries together in one big file, and there VideoToolbox moved by one page while its data did not, so one instruction that `--llrc` looks for has another distance in it. The service now knows both forms. 14.8.10 (23J643) has the files of 14.8.9 and what works there is the same: preset, wide, llrc and encode-controls.

The kext is the same as in 1.5.8. The driver functions it uses have not changed in any of the four. All of this was checked against Apple's update files, before anybody updated, and not on a card.

## 1.5.8: the video engine is not handed over half way

The hang of 2026-12-23 started before the job that hung. An encoder closed, the video engine did not turn off, and Apple's driver waited five seconds, gave up and left it marked as ready. The next encoder got it like that, waited five more seconds, and its work went to an engine that was not listening.

The kext now turns off an engine that does not rest in a second, so the next program gets it freshly loaded, and a program only gets the engine when the engine said yes. If it does not after being loaded twice, the program is told that there is no hardware encoder and can use the processor. The kext also empties what a player left in the decode queue when an encoder is open, and puts a new encoder at the start of its queue beside a player that stays open. Older cards with another video engine are left to Apple's driver.

`-vcnpoweroff` turns off only this, and `doctor.sh` shows what it did. It has run with Apple's own driver functions on a made-up card, never on a real one.

## 1.5.7: a hung video engine no longer takes the desktop with it

When a video job hangs, Apple's driver resets the queue and sends the job again marked as empty. Its video channels throw an empty job away without saying that it is done, and nobody starts the queue again, so the same job hangs every seven seconds while the desktop waits, until macOS restarts the Mac. The kext now finishes the empty job, cuts the power of the engine, starts it again and lets the other programs go on.

If the engine does not come back, or hangs four times with less than ten minutes between them, or eleven times since the Mac started, video is switched off until the next restart. The programs are told that there is no hardware video, and the rest of the card keeps working. `doctor.sh` shows what happened and `-vcnrecoveroff` turns all of this off. It has run with Apple's own driver functions on a made-up card, never on a real hang.

The kext does not look at the macOS build any more. It compares the driver functions it uses with the ones that were read, and when one changed it stays off and says which one.

## 1.5.6: optional hardware decode of HEVC wider than 4096

The new `--widedec` option of `install.sh`, `watch` and `patch` lets the GPU decode HEVC wider than 4096, up to 8192x4320. Apple's driver has two width limits in its table, 4096 for everybody and 8192 for Apple's own internal apps, and the service makes it use the second one inside each `VTDecoderXPCService`, new or already running. The limit and the change were found by Izzy (wh0ami7), who published them for Sequoia in vcn-video-decoders 1.6.0-rc3 as `widedec`. Here it covers 15.8.2, 15.8.3, 26.7.3 and 26.7.4 (25G422 and 25G429).

It is off unless you ask for it. While reading the rest of the driver for sizes above 4096 I found that it computes the 10-bit reference buffer in 32 bits and the number overflows from 13 reference pictures up at 8192x4320, so the driver would ask for much less memory than the video engine writes. The option also changes the order of those four instructions, which gives the right size, and it is always written before the width limit is lifted. Normal streams of that size use up to 6 reference pictures and were not affected. On an RX 6800 XT with 26.7.4 every picture from 4104x2304 to 8192x4320, in 8 and 10 bits, is equal to the CPU decode, and 8K decodes at 44 to 48 pictures per second. Other cards and Sequoia have not run it yet, so it stays off by default; `tests/widedec_gpu.sh` runs the same check on yours.

`watch` no longer logs a refused process again on every check when it runs as a normal user. A process that it may not signal was taken for closed. It also goes back to checking every 10 ms if the launch notifications fail while it is running, and a stop signal always ends the wait at once. These come from Izzy's version of the same loop. With nothing to do it uses the same CPU as 1.5.5.

## 1.5.5: the service sleeps until a program starts

`watch` listed every process 100 times per second, all the time, and used about 4 to 5 % of one core with nothing to do. It now waits for launchd to start a process (kqueue `NOTE_FORK` on pid 1) and looks at the list only then, plus one full check right after and then one every 2 seconds. While a program is waiting to be patched it still checks every 10 ms. If the kernel refuses the notification, or with `--llrc`, whose apps are not all started by launchd, it keeps the old polling.

Measured side by side for 30 seconds as a normal user on macOS 26.7.4: 1.83 s of CPU before, 0.11 s after. What it patches did not change.

## 1.5.4: optional HEVC intra refresh control

The service has a new off-by-default `--encode-controls` switch for `watch` and `patch` (not written by `install.sh`). On the validated AppleGVAHEVCEncoder builds it patches the property setter and the config serializer, and accepts a small command in sentinel values of the public `AverageBitRate` property (top bits `0x5643`); ordinary bitrate values pass through unchanged. Only intra refresh (mode, offset and region) is wired. VCN 3 HEVC has no QP-map rate-control call in its data processor and no temporal-layer path in the plug-in or driver, and the private keys still return -12900.

Tested on an RX 6800 XT with macOS 26.7.4 (25G429), 300 frames at 1080p: one IDR, no later IDR, and the stream changes with mode, offset and region. With the switch off the output is byte-identical to the unpatched encoder. The idea and the earlier VCN encode work are Izzy's.

## 1.5.3: optional clock floor and encoder control probe

The service has a new off-by-default `clock-floor` command. It requests the VCN clock floor with selector 258 on the video user client, checks the temperature while it holds the floor, releases the hold when the process exits, and keeps separate tables for Navi 21 and Navi 23. Unit tests use a mock transport and send no command to the GPU.

`tests/controls_test.c` encodes a short clip through public VideoToolbox and checks the private temporal-layer, reference-buffer, QP-map and temporal setting results on AMD.

## 1.5.2: low-latency H.264 on every stable build

llrc knows all six builds now: 14.8.9 (23J631), 15.8.2/15.8.3 (24H232/24H241), 26.7.3 (25G342) and 26.7.4 (25G422, 25G429). Each has its own addresses, byte patterns and header slack, checked against the extracted images and covered by `tests/llrc_test.c`. Only 26.7.3 has run on a GPU; elsewhere `status` says which image differs.

## 1.5.1: macOS 26.7.4 final (25G429)

- Kext: the HWLibs of 25G429 are the ones of 25G422 (`X6000HWLibs` `F8070234`, `X6800HWLibs`
  `C3C1D191`), already in `kX6000Builds` and `kX6800Builds`; only their labels name 25G429.
- Service: 25G429 added to `kPresetBuilds` and `kHevc10Builds` (`AMDRadeonVADriver2`
  `888CDD0A-D948-3FA0-94F4-46D6B4CB01CA`, same code as 25G422 and 26.7.3; each site found once at
  the same offsets), `kWideBuilds` (`AppleGVAHEVCEncoder` `E64B9957-1F58-3134-94D3-A16B74AB2C03`,
  every section identical to 25G422, site `0x13601`, cave `0xE78`) and `kAsyncBuilds`.
- cc and llrc: 25G429 added to `kCcBuilds` (VideoProcessing `01B6EC84-BB79-3897-94A3-DB6D8773A402`)
  and `kLlrcBuilds`. None of the 5 functions that changed in VideoProcessing or the 3 blocks of
  AppleGVA is a site; every site is the same code as on 26.7.3, instruction for instruction,
  with only rel32 and rip displacements different, each pointing at the same symbol, stub or
  string. `cc_locate` and `llrc_locate` find every piece once in the installer's cache. Until
  now cc and llrc stayed off on any 26.7.4, the release candidate included. `llrc_test` keeps
  its site addresses per build.
- Checked from the 26.7.4 installer only; not run on a card on 26.7.4.

## 1.5.0

- New service fix, *llrc* (off by default; `--llrc` or `--llrc=<apps>` turns it on, `--no-llrc` or an install
  without it turns it off): low-latency H.264 on the GPU for the apps on its list. Apps are `chrome`, `discord`,
  `whatsapp` (the default list; each also checks the vendor's Team ID) or code-signing identifiers; an identifier
  covers the app's helpers (`<id>.*`). The list lives only in the launchd plist's arguments. macOS 26.7.3 only: all
  four images must be VideoToolbox `4D2D150C-A1D1-32EC-A6A8-13644471BE15`, VideoProcessing
  `3EE0D5DE-F382-3E55-B793-03DCA33EB76E`, AppleGVA `CC4FCC4C-C670-3359-A682-BCBAEA945214` and AMDRadeonVADriver2
  `1181E2CA-31B3-3DF0-90E2-3AE70552D753`; elsewhere `status` says which one differs.
  - Client half, in every process of such an app: VideoToolbox's specification reader skips
    `EnableLowLatencyRateControl` (`lea` -> `jmp +43h`) and `VCPRateControlSessionCreate` treats it as absent
    (`jz` -> `jmp`), so the app gets `h264.gva` instead of -12902 and its software fallback.
  - Service half, only in the `VTEncoderXPCService` started for such an app: launchd starts one per client process
    and makes the client's app its responsible process (`responsibility_get_pid_responsible_for_pid`); that app's
    code signature (`csops`) is matched against the list. AppleGVA's AMD2 H.264 rate-control callback
    (`sub_7FFA0C629B44`) jumps to a 138-byte cave in AppleGVA's header slack that asks for CBR with the session's
    bitrate and frame rate (VBV one frame, QP 10..51, HRD on), for `Branch_Encoder1_AMD2` encoders only; the driver's
    `AVDVcn3AvcEncDataProcessor` vtable slot +0xA0 points to a 74-byte cave in the driver's header slack that sets
    the per-picture QP, turns filler off and resends the rate-control setup when the target changes. Caves first,
    then the slot, then the jump. Like async it is never removed from a running encoder process.
  - New compared with the research cave: the owner check. IDA shows that `Branch_Encoder2_VCE` (another layout)
    shares the callback; without the check cave A would read its fields at the wrong place.
  - Checks before any write: the four UUIDs, each pattern once in its `__text` and where IDA has it, both client
    jump targets, the callback's only caller (`call [rbx+118h]`), the encoder class name through its type info, both
    vtable slots, zero-filled header slack between the load commands and `__text`.
  - Measured (RX 6800 XT, 26.7.3). Test process, the service's own code, 720p30 noisy content, 4 then 2 Mbit/s:
    2003 kbit/s in the second after the change (Apple's: 3583, still 2829 four seconds later); 0 decode errors.
    The same through macOS's encoder processes with two clients at once, one on the list and one not: one encoder
    process each, only the listed one changed, the other one byte for byte Apple's. Earlier research (same bytes
    in a test process): within 10 % of a new target after 0.5 s (Apple's: more than 5 s); largest frame 1.19x the
    average at 2 Mbit/s (2.61x) and 1.24x at 4 Mbit/s (1.54x); at 1 Mbit/s 147 % of target (Apple's 176 %), the QP
    ceiling; latency unchanged (2.1 ms at 720p, 3.9 ms at 1080p); calm content at 1080p 8 Mbit/s 52.8 dB against
    Apple's 59.6; no GPU hang in 80+ runs. Chrome 158 (loopback WebRTC, 720p, test instance): fixed 1280x720 29.3 fps
    at 38.9 % CPU (OpenH264 19 fps, 56.6 %); under a 1 Mbit/s cap 15.6 fps and no freeze (client half alone 13.8 fps,
    1 freeze); 2412 of 2463 kbit/s after the caps (client half alone 1804); adaptive size stays at 640x360 on target,
    and below 640x360 Chrome switches to OpenH264.
  - `status` shows llrc per encoder process (with the app it was started for) and per process of the listed apps;
    `patch` and `unpatch` take such a process (`unpatch` undoes the client half; the service half stays).
  - The installed service (root, through launchd), one Mac: Chrome 158 at a fixed 1280x720, 29.1 fps, 2429 of
    2500 kbit/s, no freeze; a running Discord and WhatsApp and their encoder processes were patched in place.
  - Not run: a call in Discord or WhatsApp, a real camera or network, other SMBIOS models.
- `poke` puts a data page (the vtable) back to its own protection instead of read+execute.
- Tests: `tests/llrc_test.c` (in build.sh): the table, the caves run on the CPU against Apple's own callback (same
  output when no CBR is asked for), the lookup on this Mac's cache with 39 altered lookups refused, the app list.
  `tests/llrc_gpu_test.c` (built, not run): `inproc` runs both halves in a test process; `tests/llrc_e2e.sh` runs the
  service as the user on two clients at once.
- The kext's code is unchanged from 1.4.2 (only its version number moves).

## 1.4.2

- cc also patches `AirPlayXPCHelper`, the AirPlay sender's encoder host. For an extended or mirrored display it asks
  VideoProcessing for the usage-42 encoder, which on a MacPro7,1 / iMacPro1,1 board-id was sent to the T2 ("No
  bridgeOS device available", err -18, black screen on the receiver). The same three cc changes apply; from Izzy's
  vcn-video-decoders (VCNEncodeFix 1.5.1). Not run with a real AirPlay receiver here. `status`, `patch` and the usage
  text name it.
- TempSVCER: install.sh records what `/Library/Preferences/com.apple.VideoProcessing.plist` held (unset, true or
  false) in `/usr/local/libexec/vcnencodefix.svcer`, with whether cc set it, and `--no-cc` and uninstall.sh put that
  back instead of deleting the key; as in vcn-video-decoders' VCNEncodeFix 1.5.2. The record stays while the service
  is installed, so a second `--no-cc`, or an uninstall after `--no-cc`, leaves the value alone, and turning cc on
  again takes whatever is there then as the user's. An install from before 1.4.2 kept no record: its `false` is
  taken as "unset". Checked with a temporary plist in 13 cases (fresh installs, a value the user had set, upgrades, a
  reinstall, `--no-cc` once and twice, cc back on, a damaged record).

## 1.4.1

- *hevc10* now knows the `AMDRadeonVADriver2` that 15.8.2 and 15.8.3 share (`5D90FED3-BCBF-3475-9F4B-8FC00026D3AB`,
  at the same place in both dyld caches), so with `-vcnhevc10` the kext publishes Main10 on Sequoia too instead of
  restoring the stock properties. Read in IDA: `Vcn3Encoder::setInputAndOutputFormatParams` and
  `AVDVcn3HevcEncDataProcessor::setupDeblocking` match 26.7.3 apart from rip-relative displacements, and every function
  that uses the 0x784 slice QP offsets uses it at the same place (`AvdVcn3HevcHeaderEncode::encodeSliceHeader`
  included). The format site's replacement keeps this build's own two constant loads (both in `__TEXT`); the
  deblocking replacement is the same as 26.7.3's. The same entry is in vcn-video-decoders since its VCNEncodeFix
  1.5.1 and RyzenStatus never had it; this one was built from the binaries again and is byte-identical. Not run on 15.8
  by us. Reported by warick: Main10 worked on Sequoia with the vcn-video-decoders release and stopped with 1.4.0.
- The cc table entry for 15.8.2 is named for 15.8.3 too: VideoProcessing sits at the same address with the same size
  in both caches, and the 15.8.3 copy passes the entry's site check (all four sites found once), so cc was already
  active on 15.8.3.
- README: 26.7.4 listed under Requirements and Limitations (cc stays off there: its VideoProcessing is not in the
  table), and what testers ran on 15.8.3 and Sequoia.
- Tests: `tests/hevc10_test.c` checks that every table entry equals 26.7.3 outside rip displacements, and with
  `HEVC10_IMAGES` (copies of the driver taken out of other dyld caches) that both sites are found once; run on the
  15.8.3 and 26.7.3 copies.

## 1.4.0

- New service fix, *async* (on by default; `--no-async` turns it off), in every `VTEncoderXPCService` that loads the
  HEVC plug-in `AppleGVAHEVCEncoder` of 26.7.3 (`D2B848E1-ACD9-396B-8948-0882C65F601F`) or 26.7.4
  (`01F6B94A-A77D-3549-B18B-CBA81F4630B3`, `__TEXT` byte-identical), and the one shared by 15.8.2 and 15.8.3
  (`FD24EB7C-0B0E-3438-A43B-133E93E94EFA`): its `EncodeFrame`, the entries of `CompleteFrames` and the destructor, the
  record push and the worker dispatch are byte-identical apart from rel32 fields, the object fields are the same and
  every reference to them has a counterpart; not run on 15.8. `EncodeFrame` waited for each frame's statistics
  job and encode before returning, so the app could prepare the next frame only after the GPU was done. Six sites and
  a code page allocated within 1 GB of the plug-in move that wait to the next `EncodeFrame`, to `CompleteFrames` and
  to the destructor. On the statistics path the presentation-time push now follows the wait, and the record push and
  worker dispatch are Apple's own instructions copied after it, so every step keeps its order.
- Measured on 26.7.3 through the encoder service, the same evening, installed with and without `--no-async` (vtenc,
  every frame copied into a pool buffer, as fast as possible): 3840x2160 83 -> 106 fps, 5120x2880 48 -> 62 fps,
  7680x4320 22 -> 28 fps; 5120x2880 paced at 60 fps 48 -> 60.6 fps. With 8 reused, untouched buffers: no change.
  Bitstream byte-identical with and without, in a test process (3840x2160, 7680x4320, reordering, real time, Main10).
  OBS 33.0.1 with async: 5120x2880 @ 60 fps repeated 31 of 1210 frames (first 2 s only), 7680x4320 @ 25 fps 6 of 380,
  7680x4320 @ 30 fps still behind.
- The service writes async only while no thread is inside the encoder's frame, flush or teardown code (return
  addresses on the stacks are checked), retries for up to 30 s, and never removes it from a running process.
- Tests: `tests/async_test.c` checks the eight pieces against the plug-in on disk and writes the generated code;
  `tests/async_listing.sh` disassembles it and compares it with `tests/async_listing.txt`, for 26.7.3 and, with each
  target renamed to its 26.7.3 counterpart, for 15.8.2/15.8.3. `ASYNC_IMAGES` adds plug-in copies of other builds to
  the disk check. `tests/async_inject.c`
  (built, not run by `build.sh`) runs the service's own code on a test process.
- The kext's code is unchanged from 1.3.1 (only its version number moves); a booted 1.3.1 kext keeps working with this
  service.
- Thanks to warick, who tested the wide-frame fix on an RX 6900 XT and compared OBS on Apple Silicon: his reports
  that 5120x2880 would not hold 60 fps and that 7K and 8K fell apart after the first frames led to this fix.

## 1.3.1

- FaceTime on the GPU after a lost packet: `install.sh` sets `TempSVCER = false` in
  `/Library/Preferences/com.apple.VideoProcessing.plist` (every user) when cc is on; `uninstall.sh` and `--no-cc` remove it,
  `doctor.sh` shows it. AppleGVA's own reference list (`getReferencePictureList`) finds no reference after a lost frame
  and drops every frame up to the next keyframe with `-17694`; VideoProcessing's error policy rewrites that error to
  noErr while `TempSVCER` is unset or true, so AVConference, which compares the status with `-17694` and requests a
  keyframe, never learns of the loss and the picture freezes. With the preference off the error goes through.
  Measured with the real decoder (Navi 21, 25G342, one frame in 30 lost): 150 of 295 frames out and five 29-frame
  freezes before; 295 of 295, same quality as the clean stream, when the keyframe arrives on the next frame. The
  keyframe request itself is checked in AVConference's code only, not in a call. Software decoding now asks for a
  keyframe too instead of showing a damaged picture.

## macOS 26.7.4 (25G422) (RyzenStatus 1.90.0)

- Kext: 26.7.4 added to `kX6000Builds` (`F8070234-57B0-3107-AC79-F3AA1C816072`) and
  `kX6800Builds` (`C3C1D191-CC3D-38F3-BBBE-2F99B74FE0F1`), routed by symbol:
  `_PEM_CWDDEPM_PMRequest` is still exported, and its Hex-Rays output is identical to 26.7.3's.
- Service: 26.7.4 added to `kPresetBuilds` and `kHevc10Builds` (`AMDRadeonVADriver2`
  `F7D8F584-9EC1-39DB-857C-769697294957`, same code as 26.7.3; each site found once) and to
  `kWideBuilds` (`AppleGVAHEVCEncoder` `01F6B94A-A77D-3549-B18B-CBA81F4630B3`: `__TEXT` and
  `__DATA` byte-identical to 26.7.3, site `0x13601`, cave `0xE78`). The wide patch's CPU test
  now runs at the 26.7.4 site too.
- Checked from the 26.7.4 installer (release candidate) only; not run on a card on 26.7.4.

## 1.3.0 (RyzenStatus 1.90.0)

- New service fix, *cc* (on by default; `--no-cc` turns it off), in every `ContinuityCaptureAgent` and
  `avconferenced`, the processes that handle Continuity Camera and FaceTime calls. Three changes in VideoProcessing:
  - Decoding: both decode the other side's video through AVConference, which puts `DecoderUsage = 1` in the decoder
    specification before VCPDec adds it again; with it AppleGVA takes its FaceTime path and the AMD driver refuses
    (`[HEVC] GVA ERROR: Couldn't set the stream resolution`), so the HEVC stream was decoded by the CPU. VCPDec's own
    removal of that key before the hardware decoder now runs for every codec, and
    `VCPDecompressionSessionSetProperty` drops the same key as a property with Apple's own check for it.
  - Encoding: on a MacPro7,1 or iMacPro1,1 board-id VideoProcessing sends FaceTime's encoder
    (`VCPCompressionSessionCreate`, usage 42) to the T2's remote encoder (`No bridgeOS device available`, -18, no
    outgoing video) and `VCPCodecCopyProperties` reports H.264 as unsupported, so FaceTime asks for HEVC, which the
    local path refuses. A 2-byte jump over the check's two board-id compares (the string is still released, the
    `BridgeEncode` preference still works) makes H.264 offered and the encoder local (`h264.gva` when hardware is
    required).
  - A process an earlier service patched only partly (the same sites) is completed; `status` shows `partly patched`.
- Builds: VideoProcessing of 15.8.2 (24H232) and 26.7.2/26.7.3 (25G332/25G342, the same file). Elsewhere cc stays
  off and `status` and the log say why.
- `tests/cc_test.c` (run by `build.sh`): every site found once, refusals of altered layouts, original and patched
  code run on the CPU with the calls recorded, and on this Mac every site, string and call checked in the running
  VideoProcessing. `tests/ftenc_test.c` (built, run by hand on a Mac Pro or iMac Pro board-id) asks VideoProcessing
  for FaceTime's encoder before and after writing the patch in its own process.
- Run: decoder part with a real iPhone camera on an RX 6900 XT, 15.8.2 (`Created HW video decoder`, 5 to 9 ms a
  frame); encoder part with `ftenc_test` on an RX 6800 XT, 26.7.3, MacPro7,1 SMBIOS (before `VCPCodec_AVC1` 0 and
  -18, after `Created video encoder with usage 42 on macOS` and 30 H.264 frames). No FaceTime call tested.
- Only the service changed; the kext's code is the same as 1.2.6 (no EFI update or reboot needed for cc).

## 1.2.6 (RyzenStatus 1.89.0)

- Service (`hevc10`, on by default; `--no-hevc10` turns it off): fixes two bugs in
  `AMDRadeonVADriver2` that broke 10-bit HEVC (Main10) hardware encodes on VCN 3:
  - `Vcn3Encoder::setInputAndOutputFormatParams` sent 8-bit NV12 in the VCN input format
    packet even for a 10-bit HEVC session (producing a green striped picture, ~7 dB PSNR),
    because the encoder context receives NV12 and its `x420` branch leaves the packing
    format at 0. It now sets 10-bit and P010 from the session's 10-bit SPS flag (8-bit
    HEVC, H.264 and RGB are unchanged).
  - `AVDVcn3HevcEncDataProcessor::setupDeblocking` copied only `pps_cb/cr_qp_offset` (0, 0)
    into the VCN deblocking packet and ignored `slice_cr_qp_offset = -3` (which
    `AppleGVAHEVCEncoder` sets for 10-bit and the driver writes into the bitstream), scaling
    Cr by ~0.73x (V PSNR 20.4 dB). It now adds the slice's cb/cr QP offsets to the
    picture's before sending the packet, as Mesa does (0 + 0 for 8-bit).
- Validated only on macOS 26.7.3 (`25G342`, `AMDRadeonVADriver2` UUID
  `1181E2CA-31B3-3DF0-90E2-3AE70552D753`). Tested live on an RX 6800 XT (1080p60 `p010le`
  `testsrc2`, `hevc_videotoolbox -profile:v main10 -allow_sw 0`): PSNR Y 47.0, U 43.7,
  V 46.1 dB, no GPU errors.
- Kext + service Main10 gate (`hw.vcnhevc10`, root-only sysctl): with `-vcnhevc10` in
  `boot-args`, the 1.2.6 kext validates the accelerator at match time and holds Main10
  back (`VCNHEVC10` = `waiting for vcnencodefix service`) until `vcnencodefix watch`
  confirms the `hevc10` driver patch is active and SIP allows access, then writes `1` to
  `hw.vcnhevc10` to publish `IOGVAHEVCEncode` = `"2"` and profile 2. If the macOS build
  is not validated, `--no-hevc10` is passed, or the service stops, the service writes `0`
  and the kext restores the original properties (`off: service says the driver patch is
  not active`) so VideoToolbox never routes 10-bit HEVC to an unpatched driver. Needs the
  1.2.6 kext on the EFI and a reboot; without the new kext (or on a Mac without the kext),
  `vcnencodefix` logs once that `hw.vcnhevc10` is not present and nothing changes.

## 1.2.5 (not released)

- Kext: added an experimental, opt-in boot argument `-vcnhevc10` (off by default, not run
  on a GPU yet). When set, the kext watches for `AMDRadeonX6000_AMDGraphicsAccelerator`
  instances on supported AMD GPUs and sets `IOGVAHEVCEncode` to `"2"` (if below 2) and adds
  profile 2 (HEVC Main10) to a copied `IOGVAHEVCEncodeCapabilities` dictionary. Its state
  is published in the `VCNHEVC10` property on `IOResources` (`off`, `set on <class>`, or
  `not set: <reason>`). Without `-vcnhevc10`, behavior is unchanged.

## 1.2.4 (not released)

- The kext sets the clock floor only on chips whose video clock levels were read, so the
  floor stays inside them. The same driver family runs chips whose top levels are below
  the floor (an RX 5600 XT table: VCLK 1267, DCLK 1086 MHz, against 1322 and 1225), and
  1.2.3 sent it to every chip. Now:
  - Navi 21 (device-id 0x73A0 to 0x73AF, 0x73BF): 132297 as before. This Mac's own
    table (`PP_PhmSoftPowerPlayTable`) has VCLK 363/1400 and DCLK 317/1225 MHz.
  - Navi 23, the RX 6600 family (0x73E0 to 0x73EF, 0x73FF): the same value, which lands
    inside its levels: two published RX 6600 XT tables have VCLK 690/1429 and DCLK
    572/1250 MHz. Not run on a card; the state says so.
  - Any other AMD GPU (RX 5000, Navi 22): off, unless `vcnfloor=N` is on the boot
    arguments, which is taken as the user's own value. When Lilu cannot list the GPUs, it
    works as before.
- The chip rule is in `kext/floor_logic.hpp`; `tests/floor_test.cpp` checks it against
  every AMD 0x73xx device-id in pci.ids (0x73F0 is Navi 33, not Navi 23) and the floor
  against each table's levels.
- The installers still stop on a card that is not a Navi 21; their message now says what
  the kext does on Navi 23.
- Booted on an RX 6800 XT (26.7.3): state "active: encode", `test.sh` 102 fps (preset) and
  p50 21.3 ms (floor), the same as 1.2.3. Not run on a Navi 23.

## 1.2.3 (not released)

- Scripts: `install.sh`, `uninstall.sh`, `doctor.sh` and `test.sh` run the system's own tools only (`PATH`
  set), whatever PATH sudo kept, and clear the quarantine flag with `xattr -s` so a link in the package does
  not make root clear it on the link's target.
- Kext: the log of the first 32 floored requests now takes its slot atomically, so two encode sessions at once
  cannot go past the cap.
- Tool: `patch <pid>` and `--interval` refuse anything that is not a whole number (atoi read `abc` as 0). The
  pid list survives a failed allocation, the log reopen keeps standard output when `open()` returns 1 or 2, and
  the free space checked for the wide patch must also be inside the file.
- config.plist editing (`efi`): every allocation is checked, and a path too long for the temporary or backup
  name stops with an error instead of using a cut name.
- watch: an encoder service macOS refuses access to (SIP Debugging Restrictions on) was asked again on every
  full scan, four times a second, with one log line each time, for as long as it ran. It is now logged once and
  remembered like a patched service. A failed allocation of the pid lists no longer leaves a NULL list in use,
  and `--interval` takes 20 to 60000 ms (a negative value used to become a huge one).
- vcnencodefix and vtenc are built for macOS 14.0 again. 1.2.2 built them for 26.0, so on Sonoma and Sequoia, which
  the patch tables cover, they would not start at all. Built clean for 14.0 with no availability warning; not run on
  14 or 15 here.

- The service reopens its log after newsyslog rotated it. launchd opens the log once and newsyslog renames it at
  1 MB, so the service went on writing into the renamed file and /var/log/vcnencodefix.log stayed empty until the
  next restart (test.sh --wide then skipped its encode). Tried: the line after a rename goes to a new file.
- install.sh checks everything that can refuse before the first change: OpenCore on the EFI, Lilu and its version
  (1.7.0 or newer, from the kext's own requirement), Lilu enabled, a config entry it can write (a disabled entry,
  one before Lilu or with other settings is refused instead of failing after the service and the kext were
  already replaced), and free space. The service files are staged first and the old service is only stopped once
  that worked; the script waits for launchd to let go of it before starting the new one. The kext is swapped
  through a .old copy with Ctrl-C held back. Exit status 2 when the service does not stay running.
- uninstall.sh checks --efi before removing anything, removes the launchd plists before the binary (a plist left
  alone would start a missing binary every 30 s), fails when the kext cannot be deleted, and removes leftover
  .new/.old copies. Empty, relative and "/" --efi paths are handled in both.
- doctor.sh shows the service's options and whether the installed binary is the package's, reads the boot
  arguments the kernel started with, and always ends with 0.
- test.sh --wide only counts log lines written during the test (an old line about a reused pid could let a
  5120-wide encode through unpatched), stops its encode if the test is interrupted, refuses unknown options and
  returns failures.
- The config editor: efi-check no longer says "add updates it" for an old entry before Lilu, which add refuses; an
  entry removed from a file with CRLF line ends keeps the rest of the file as it was.
- efi_test.sh resolves its arguments before changing folder and refuses a missing tool or sample, which had let two
  refusal tests pass.

## 1.2.2

- The service needs SIP's Debugging Restrictions off (bit 0x4 of csr-active-config). With them on, macOS refuses
  the service access to Apple's encoder process even as root, so nothing was patched and the log only said
  "task_for_pid failed ((os/kern) failure)". This was never documented: the test machine had SIP fully relaxed. In
  15.8.3's AMFI (checked in IDA), root only gets the task port of such a process when csr_check(CSR_ALLOW_TASK_FOR_PID)
  allows it.
- `vcnencodefix status` (and so doctor.sh and install.sh) shows an "access" line: allowed, or REFUSED with what to
  change. install.sh warns but still installs. The service logs a warning at start and names SIP in each refused
  access.
- README: the requirement, how to set it in OpenCore, and a troubleshooting entry.
- The service ran as a launchd Background job, i.e. at priority 4. When the CPU was busy it could notice a new encoder
  service late: once 1.6 s after launch while OBS started a 5120x2160 recording, and up to 561 ms with every core
  loaded (normally 25-100 ms). OBS sends its first frame about 260 ms after the launch, and an unpatched encode wider
  than 4096 stalls the GPU. The job is now ProcessType Interactive. Its CPU use stays about 0.5% of one core.
- The 10 ms check looked at each new pid once. launchd starts the service in a fork of itself (about 1 ms), then
  xpcproxy (about 11 ms with every core loaded), then the service, so a pid caught in one of the first two stages
  waited for the next full scan (up to 250 ms; measured up to 235 ms with every core loaded). Such a pid is now
  checked again on every tick until it becomes the service.
- The kext is unchanged from 1.2.1 except for the version number.

## 1.2.1

- install.sh --efi wrote the kext's OpenCore entry with MinKernel 25.0.0 (Tahoe), so on macOS 14 and 15 OpenCore
  skipped VCNEncodeFloor.kext and doctor.sh said "not loaded". This came from 1.0.0, when only Tahoe was supported,
  and was missed when 1.1.0 added Sonoma and Sequoia. New entries now use MinKernel 23.0.0, the same range as the
  kext's Lilu configuration.
- efi-add updates an entry written by 1.0.0 to 1.2.0 in place: it changes only that MinKernel line, verifies the
  result and keeps a backup. Running `sudo ./install.sh --efi /Volumes/EFI` again is enough. efi-check reports such
  an entry as "old entry".
- doctor.sh: on macOS 14/15, "not loaded" now points to that fix.
- The kext and the service are unchanged from 1.2.0 except for the version number.

## 1.2.0

- VCNEncodeFloor.kext also hooks AMDRadeonX6800HWLibs, the second Navi 21 power library in macOS. macOS loads
  AMDRadeonX6000HWLibs for the RX 6800 / 6800 XT / 6900 XT, but setups with NootRX load AMDRadeonX6800HWLibs instead,
  and there the clock floor stayed at "waiting for AMDRadeonX6000HWLibs". PEM_CWDDEPM_PMRequest is the same code in
  both libraries (Hex-Rays: only the source line numbers of its log calls differ), in 14.8.9, 15.8.2, 15.8.3 and
  26.7.3; 14.8.9 ships X6800HWLibs stripped too, so there it is routed at its offset after a 32-byte compare.
- Each library keeps its own trampoline, so a Mac with two Navi 21 cards that load both is handled.
- Not run on a GPU with X6800HWLibs: the floor value was measured on an RX 6800 XT, and other cards' clock levels come
  from their own VBIOS.

## 1.1.0

- Supports macOS 14.8.9 (23J631), 15.8.2 (24H232), 15.8.3 (24H241) and 26.7.3 (25G342). Each patch keeps a table of
  validated builds (LC_UUID) with the exact bytes it expects; any other build is still left alone.
  - Apple's HEVC encoder plug-in is the same file in 15.8.2 and 15.8.3; the call site moved (0x13780 on 15.8.x,
    0x142CA on 14.8.9) and on 14.8.9 two kept register moves differ. The Metal kernel uses only
    thread_position_in_grid in every build.
  - AMDRadeonVADriver2 is the same in 15.8.2 and 15.8.3; on 14.8.9 only the jump distance after the preset load
    differs. VAUveEncoder::EncodePicture reads the preset the same way in all of them.
  - AMDRadeonX6000HWLibs: 15.8.x is identical to 26.7.3 in PEM_CWDDEPM_PMRequest, PP_Cwdde and PEM_ClockChange;
    14.8.9 ships the kext without symbols, so the kext routes the function at its offset after comparing its first
    32 bytes. The payload layout (client type +16, minMclk +36, VclkFloor +60) is the same in every build.
- VCNEncodeFloor.kext loads on Sonoma to Tahoe (it was Tahoe only).
- tests: the wide-patch CPU test runs once per validated build of the plug-in.
- Only 26.7.3 has been run on a GPU. The other builds were checked in IDA and with the CPU test only.

## 1.0.1

- vcnencodefix: new encoder services are found within about 10 ms of launch instead of up to 250 ms. In OBS at
  5120x2160 the first frame arrived before the service was patched and stalled the GPU once at the start.
- vcnencodefix: log lines have milliseconds; the wide patch is applied before the preset patch.
- doctor.sh: fixed the kext state and pid display. test.sh: fixed a message error in the wide test.
## 1.0.0

First release, for macOS 26.7.3 (25G342) on Navi 21.

- VCNEncodeFloor.kext: VCN clock floor for hardware encode sessions (Lilu plugin). Checks the AMDRadeonX6000HWLibs
  build before hooking it and publishes its state on IOResources.
- vcnencodefix service: VCN speed preset for every encode; HEVC widths above 4096 no longer stall the GPU.
- install.sh / uninstall.sh, including the OpenCore config.plist entry (backup and verification).
- doctor.sh and test.sh.
