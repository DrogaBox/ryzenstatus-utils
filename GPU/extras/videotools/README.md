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
- `flow/`: float DIS-like optical flow (pyramid, structure tensor, patch
  inverse search with Gauss-Newton, weighted densification and Red-Black
  variational refinement), in C (`oflow.c`) with an independent twin test
  (`test_gemelo.c`), Metal kernels (`oflow_kernels.metal`, every kernel checked
  against its C twin within 1e-3, relative for SSD) and a chained GPU engine
  (`flowmetal.m`) with IOSurface/CVPixelBuffer input and output, both flow
  directions and interpolation at any phase t. `flowmetal` is the raw RGB and
  benchmark CLI; `flowvideo` reads a video, writes 2x or absolute-fps output
  and encodes HEVC with VideoToolbox. `vtflow.h` keeps the VTFrameProcessor
  C interface for a future plug-in (unsupported on this AMD system).
  `tests/quality.py` computes EPE on MPI-Sintel final and PSNR/SSIM on
  Vimeo-90K random triplets (seed 7).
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
- `layers/`: HEVC with alpha and MV-HEVC stereo from ordinary single-layer VCN
  hardware HEVC encodes. `layerjoin.c` restamps the second layer (AuxId 1 alpha
  or simulcast view 1), gives the parameter sets distinct ids and rewrites the
  VPS extension and SEI; `movwrite.c` writes the `muxa`/`hvc1`+`colr` alpha MOV
  and the `hvc1`+`lhvC`+`colr`+`vexu`+`hfov` stereo MOV. `vcnlayers` is the CLI:
  `alpha <image-dir-or-video> out.mov` encodes colour and a luma-only alpha
  layer, `stereo <left> <right> out.mov` encodes two eye layers, `join-alpha`,
  `join-stereo` and `split` work on HEVC files. The hardware encoder can insert
  extra IDRs on its own, so the CLI retries with the union of both layers'
  keyframes until the frame types match. `layers/test_layers.sh` runs small PNG
  sequence tests under the machine lock. `check_layers.m` reads a finished MOV
  with AVFoundation and CoreMedia and walks its VPS extension to the last bit;
  the test script runs it. For stereo it checks the layer-to-eye mapping and the
  spatial metadata. For alpha it checks Apple's alpha profile field by field,
  decodes to BGRA and compares colour and transparency with the source images.
  The two eyes are independent layers by default. `layerjoin simulcast --dep`
  declares the right eye as dependent on the left without changing the coded
  pictures, for decoders that expect the usual MV-HEVC layer structure.

Measured on the RX 6800 XT (26.7.4, 25G429) under the machine lock:

- HDR10+ Metal kernel: bit-exact against the scalar analyzer at 256x192, 321x177
  and 1920x1080; 6.3 ms per 1080p frame.
- MCTF Metal search and blend: bit-exact against the C twin for 1-2 references
  and odd sizes; 21 ms per 1080p frame on the GPU.
- Flow Metal engine: 1080p medium 19.1 ms (fast 12.7 ms), 4K medium 76.7 ms
  (fast 52.3 ms) per pair on the RX 6800 XT; kernels match the C twins within
  1e-3 (SSD relative 3.3e-6, interpolation 1 ulp).
- Flow quality on Mac: MPI-Sintel final subset (35 pairs, 4 scenes) GPU EPE
  14.09 px vs C 14.06 px; Vimeo-90K 40 random triplets seed 7 GPU PSNR
  32.92 dB / SSIM 0.9469 vs C 32.84 / 0.9466 and aobmc 32.52 / 0.9262.
- Flow video CLI: 640x360 24 fps clip to 60 fps HEVC in 0.244 s end to end
  (480 fps output, 8.0x realtime); 2x to 48 fps in 0.350 s (268 fps).
- Metal transform kernel bit-exact for all rotate/flip/crop cases; 4K rotate
  7.4 ms against 3.8 ms for `VTPixelRotationSession`.
- VCN scheduler host test passes. Two concurrent decodes (AV1 30x5 frames plus
  VP9 5x217 frames) took 3.80 s against 5.72 s one after the other (1.50x).
- Public VT probe: VTFrameProcessor and VTMotionEstimationSession unsupported
  on AMD; MV-HEVC stereo decode/encode unsupported; the muxed-alpha HEVC
  hardware and software encoder IDs both return -12908.
- VCN layers: `com.apple.videotoolbox.videoencoder.hevc.gva` encodes colour and
  luma-only alpha (or left and right eyes) with identical frame types after the
  keyframe retry; ffmpeg decodes each layer bit-exact against the separate
  encodes (alpha plane and base plane, both stereo views). AVFoundation reads
  the alpha MOV with `ContainsAlphaChannel=1` and `StraightAlpha` and decodes
  BGRA frames; Safari plays it over the page background with transparency. The
  stereo MOV advertises both eye views and a 64 mm baseline, while
  `VTIsStereoMVHEVCDecodeSupported` stays false on this Mac; ffmpeg cannot
  select the independent view by id, so the split mode verifies it. A
  single-layer side-by-side hardware encode at the same total bitrate is
  20,518 bytes against 21,600 bytes for the joined simulcast stream (about 5%
  larger for simulcast).

Results and limitations are in the report for this work.
