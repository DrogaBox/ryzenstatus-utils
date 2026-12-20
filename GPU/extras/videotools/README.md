# Video prototypes: HDR10+, temporal denoise, flow, Metal ops, scheduler

These are small working prototypes taken from Izzy's reference code and completed
for macOS. They do not patch Apple's drivers or load a kext. Run
`./build.sh` under the machine lock; `--host-only` skips every GPU call.

- `hdr10plus/`: SMPTE ST 2094-40 analyzer and T.35 SEI writer from the reference
  code, with a Metal histogram kernel. `metal_check.m` compares the kernel with
  the scalar analyzer and times 1080p. Use `hdr10plus_analyze` to make the x265
  JSON and SEI dump from `gbrp10le` video.
- `denoise/`: causal motion-compensated temporal filter (16x16 blocks, 1-2 past
  frames, integer bilateral LUT, block SAD cutoff, noise estimate from SAD
  median) from the reference code, plus `metal_check.m` which runs search and
  blend kernels and compares every frame bit for bit with the C twin. The CLI
  reads raw planar YUV420 frames on stdin and writes filtered frames on stdout.
- `flow/flowtool`: the reference single-level optical flow with a corrected
  bilinear bidirectional warp for frame interpolation, and a 2x Lanczos3
  upscaler. `flowtool test` measures midpoint PSNR against linear blending and
  upscale PSNR against nearest neighbour on synthetic patterns.
- `metalops/metalops.m`: one Metal compute kernel does crop, 90/180/270
  rotation and horizontal/vertical flip in a single pass; a second converts
  BGRA to limited-range NV12. The test checks every operation against a CPU
  reference and times a 4K rotate against `VTPixelRotationSession`.
- `sched/`: VCN0/VCN1 capability table and scheduler (AV1 and legacy decode
  pinned to VCN0, VP9/HEVC balancable to VCN1) with a host test.
- `probes/vtprobe.m`: public VideoToolbox query for HEVC encoder properties,
  alpha encoding, MV-HEVC support, VTFrameProcessor support and
  VTMotionEstimationSession support. It records what the running system offers
  so a feature is not built on an API that returns an error.

Measured on the RX 6800 XT (26.7.4, 25G429) under the machine lock:

- HDR10+ Metal kernel: bit-exact against the scalar analyzer at 256x192, 321x177
  and 1920x1080; 6.3 ms per 1080p frame.
- MCTF Metal search and blend: bit-exact against the C twin for 1-2 references
  and odd sizes; 21 ms per 1080p frame on the GPU.
- Flow interpolated midpoint PSNR 25.14 dB against 13.08 dB linear blending;
  2x Lanczos3 upscale 54.91 dB against 44.36 dB nearest neighbour.
- Metal transform kernel bit-exact for all rotate/flip/crop cases; 4K rotate
  7.4 ms against 3.8 ms for `VTPixelRotationSession`.
- VCN scheduler host test passes. Two concurrent decodes (AV1 30x5 frames plus
  VP9 5x217 frames) took 3.80 s against 5.72 s one after the other (1.50x).
- Public VT probe: VTFrameProcessor and VTMotionEstimationSession unsupported
  on AMD; MV-HEVC stereo decode/encode unsupported; the muxed-alpha HEVC
  hardware and software encoder IDs both return -12908.

Results and limitations are in the report for this work.
