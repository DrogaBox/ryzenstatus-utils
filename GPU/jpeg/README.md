# JPEG decoder

`VCNJpeg.kext` decodes JPEG and Motion JPEG on the JPEG block of the VCN of a Navi 21 card
(RX 6800, 6800 XT, 6900 XT). Apple's driver carries the code that runs this block but never
starts it. The VideoToolbox plug-in `JPEGVCNDecoder.bundle` (`decode/jpeg/`) hands pictures
to the kext. Apps that play or read Motion JPEG through VideoToolbox (`jpeg` and `dmb1`:
webcam recordings, some cameras' clips) then decode on the GPU instead of the CPU.

It is optional, off by default, and for macOS 14 to 26. Apple's driver was read in 14.8.9,
14.8.10, 15.8.2 to 15.8.5 and 26.7.3 to 26.7.5. On another build the kext works if the driver's code is the
same, which it checks by itself; if not, it does nothing, says why in its state, and
VideoToolbox uses Apple's software decoder as before.

Still pictures opened by Preview, Photos or Safari do not go through VideoToolbox. They are
not changed.

## How it works

- When the driver starts its video queues, the kext creates the JPEG queue next to them and
  takes one block of buffers (48 MiB by default) from the same allocator. Both have to
  happen then: memory taken from it later lands on addresses the accelerator already uses.
- A program reaches the kext through the accelerator's video context: the connection every
  program that decodes video may open. The kext answers only its own requests there, and
  checks every size and every JPEG before the block sees it.
- One program decodes at a time. It loses its turn after 2 s without a request, or after 5 s
  in all (then it waits 2 s before it may take it again), and a program that was turned
  away gets the next turn. The kext does not pick programs: VideoToolbox runs the plug-in
  inside whichever program decodes Motion JPEG.
- When a turn ends, the kext clears the picture and the JPEG it was given.
- The block is powered only while pictures arrive. The first one asks PowerPlay for it the
  way the driver asks for a VCN session, and starts the queue. Two seconds after the last
  picture the kext stops the queue and gives the power back.
- Before the Mac sleeps the kext stops the queue and gives the power back, and nobody gets the
  decoder until the Mac is awake again. Apple's driver does not know about this queue, so a
  block left on would come back without its settings and no picture would ever finish.
- When a picture does not finish within 3 s, the kext resets the block, stops its queue and
  powers it down, as Linux does, and the next picture starts it again from nothing. Two in a
  row without a good one between them rest the decoder for a minute; six within ten minutes of
  each other stop it until the next restart. A picture that writes past its buffer stops it at
  once. New sessions go to Apple's software decoder meanwhile. This was tested on a made-up
  card only (`tests/block_test.cpp`): nobody hung a real one to try it.
- When the driver loads, the kext finds every function it uses or relies on (47 of
  `AMDRadeonX6000HWLibs`, 5 of `AMDRadeonX6000`) by symbol, or by its code in macOS 14, whose
  HWLibs has none, and compares the whole code of each with what was read. A macOS update that
  leaves them alone changes nothing. If one instruction differs, the kext stays off and its
  state says so and names the function. Another plug-in may route the same functions, before
  or after it.

## Install

```bash
install/jpeg.sh check                          # changes nothing
sudo install/install.sh --with-jpeg            # the kext on the EFI, the plug-in on the system volume
```

Or part by part: `sudo install/jpeg.sh install` and `sudo install/decoders.sh install --jpeg`.
Then reboot.

Boot arguments:
- `-vcnjpegoff` turns the kext off.
- `vcnjpegpool=<MiB>` sizes the block of buffers, from 8 to 128. The Mac cannot use
  that memory for anything else. The default, 48, holds video up to 5760x2880 in 4:2:2; 4K needs
  about 24 and 7680x4320 needs 96. Up to 1.0.3 the default was 128. A video that does not fit goes to
  Apple's software decoder.

## What it takes

Baseline JPEG, 8 bits, three components, 4:2:0 or 4:2:2, up to 16384 x 16384 (within the
buffer). Motion JPEG without Huffman tables of its own gets the standard ones.

Progressive JPEG, 4:4:4, grey and CMYK are refused. VideoToolbox then uses Apple's software
decoder.

Restart intervals (DRI) stay in the JPEG the block is given, as Mesa gives them on Linux:
the block reads them from the stream, there is no register for them.

Not tried on the GPU yet: whether the block ever reads the JPEG past the write pointer the
kext sets (the read buffer's size is "unbounded", `0xfffffff0`, as on Linux). If it does,
it reads zeros, because the rest of the JPEG buffer is cleared. A JPEG with a restart
interval has not been decoded on the GPU either.

## Build and test

```bash
jpeg/build.sh tests      # the kext and the host tests (needs tools/bootstrap.sh once)
jpeg/tests/run.sh        # the tests: commands, the door, when the block is powered
```

`jpeg/tests/run.sh` also compares the decode job with the commands of Apple's own driver
code and of Mesa when it has them: `KDK=` points at the KDK of 26.7.3, `MESA_DIR=` at a
copy of Mesa. Without them, those parts are skipped.

The GPU test is `decode/tests/gpu/vtjpegtest`: it decodes Motion JPEG clips through
VideoToolbox and compares every frame with FFmpeg's.

`kext/jpeg_code.hpp` (the functions the kext checks at load) is made by
`kextcheck/gen_table.py` from `kext/jpeg_code.txt` and the kernel collections of the macOS
builds that were read. `kextcheck/build/check_build` says whether another build has the same
code; see [docs/macos-updates.md](../docs/macos-updates.md).
