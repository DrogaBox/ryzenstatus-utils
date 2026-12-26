// patches.c - the user-space patches applied by vcnencodefix: preset, wide
// and hevc10 inside VTEncoderXPCService, cc inside ContinuityCaptureAgent and
// avconferenced, widedec inside VTDecoderXPCService.
//
// 1. preset (AMDRadeonVADriver2, VAUveEncoder::EncodePicture)
//    The driver reads the VCN preset from VAUveEncoder+0xA0 on every frame and,
//    when it is not 0, appends the firmware's "preset encode mode" packet.
//    Nothing in Apple's stack sets that field, so the firmware default is used,
//    which is slower than any preset. The patch turns the load into a constant:
//        mov eax, [rbx+0A0h]      8B 83 A0 00 00 00
//    ->  mov eax, <op> ; nop      B8 xx xx xx xx 90
//
// 2. wide (AppleGVAHEVCEncoder, -[MetalFrameStatisticsContext
// execute:prevBuffer:syncMode:])
//    For every frame the HEVC plug-in runs the Metal kernel frameStats16x16Tex
//    over a grid of (width/16) x (height/16) threads, dispatched as
//    numThreadgroups = (1, height/16, 1) with threadsPerThreadgroup =
//    (width/16, 1, 1). That pipeline allows at most 256 threads per group on
//    Navi 21, so any width above 4096 asks for more than the limit and the
//    GPU's compute channel hangs for seconds on every frame. The kernel only
//    uses thread_position_in_grid (no threadgroup memory, barriers or
//    threadgroup ids; read from the AIR of
//    AppleGVAHEVCFrameStatistics.metallib), so the same grid can be split
//    differently. The patch changes the arguments right before
//    dispatchThreadgroups:threadsPerThreadgroup:, on every frame:
//        t = threadsPerThreadgroup.x; g = 1;
//        while (t > 256 && t is even) { t /= 2; g *= 2; }
//        if (t > 256) { g *= t; t = 1; }
//        threadsPerThreadgroup.x = t; numThreadgroups.x *= g;
//    The grid is unchanged, and for widths up to 4096 the arguments are exactly
//    the original ones. At the call site the original argument copy is kept,
//    followed by a jump to 56 unused bytes between the end of the load commands
//    and __text (zero-filled, mapped executable with the rest of __TEXT), which
//    hold the code above, the selector load the call site gave up, and the jump
//    back.
//
// 3. cc (VideoProcessing, inside ContinuityCaptureAgent and avconferenced)
//    Continuity Camera and FaceTime decode the other side's video with
//    AVConference, which creates the decoder through VideoProcessing's VCPDec.
//    Both put DecoderUsage = 1 (kVTVideoDecoderSpecification_Usage) in the
//    decoder specification: AVConference itself (VideoDecoder_NewFormat_
//    InitDecoder, CFDictionarySetValue), and VCPDec again
//    (CFDictionaryAddValue, which keeps the value already there). With that key
//    AppleGVA takes its FaceTime path, which the AMD driver refuses ("[HEVC]
//    GVA ERROR: Couldn't set the stream resolution"), and VCPDec falls back to
//    software. No preference avoids it (FaceTimeDecoder in
//    com.apple.VideoConference only flips a flag). AVConference then sends the
//    same key as a session property (kVTDecompressionPropertyKey_Usage, the
//    same string), which VCPDecompressionSessionSetProperty passes on for HEVC.
//    Apple's own code already handles both for other codecs on a few Mac Pro /
//    iMac Pro board-ids: before the hardware decoder it removes the key from
//    the specification (and puts it back for the software retry if the
//    hardware one fails), and it skips the property ("skip %@ property to
//    avoid usage conflict with decoder description"). The patch makes both run
//    for every codec and board-id:
//    A: before the hardware decoder, the codec check that skips the removal
//       for HEVC becomes a short jump straight to the removal:
//           cmp eax, <fourcc> ; jg ...   3D xx xx xx xx 7F xx
//       ->  jmp removal ; nop            EB xx 0F 1F 44 00 00
//    B: in VCPDecompressionSessionSetProperty, the flag test that leads to the
//       codec and board-id checks becomes a jump straight to Apple's own
//       DecoderUsage check: the key is skipped, every other key takes the
//       path the original took for a session with the flag set (checked: that
//       check's "not DecoderUsage" jump lands exactly there).
//           cmp byte [rbx+XX], 0 ; jz codec_checks   80 7B XX 00 0F 84 ..
//       ->  jmp usage_check ; nop                    E9 xx xx xx xx 0F 1F ..
//    K, never written, pins the key: VCPDec's load of
//    kVTVideoDecoderSpecification_Usage into the stack slot that A's removal
//    reads, and the same key B's check loads.
//    Only the patched process's copy of the pages changes. A test with an
//    interpose library that drops the same key from the specification and
//    the property gave "Created HW video decoder" at 60 fps on an RX 6900 XT
//    (15.8.2, Continuity Camera).
//    E: FaceTime's encoder. avconferenced creates it through
//       VCPCompressionSessionCreate with usage 42, and on the board-ids
//       iMacPro1,1 and MacPro7,1 a check sends that session to the T2's
//       remote encoder (SideCar), which a Mac without a T2 does not have: "No
//       bridgeOS device available", error -18, no video. The same check makes
//       VCPCodecCopyProperties report H.264 as unsupported for usage 42, so
//       AVConference offers HEVC, which the local path refuses ("No HEVC video
//       encoder support for FaceTime on Mac yet"). Apart from the board-ids
//       the check returns true only when the BridgeEncode preference is set
//       and a bridge device really exists. The patch jumps over the two
//       board-id compares to the release of the board-id string and that
//       preference check, so the board-id no longer counts:
//           lea rsi, <board-id 1>       48 8D 35 xx xx xx xx
//       ->  jmp release ; (dead bytes)  EB 2A xx xx xx xx xx
//       Then H.264 is reported as supported and the session is a local
//       VideoToolbox one (h264.gva when hardware is required). Checked on this
//       code in a test process on a MacPro7,1 board-id (26.7.3, RX 6800 XT):
//       before, VCPCodec_AVC1 0 and VCPCompressionSessionCreate -18; after,
//       VCPCodec_AVC1 1 and an H.264 session with hardware required that
//       encoded 30 frames (tests/ftenc_test.c). Not yet run in a FaceTime
//       call.
// 4. hevc10 (AMDRadeonVADriver2, VCN 3 HEVC 10-bit encode)
//    Two sites in the driver's __text are patched as one unit:
//    a) Vcn3Encoder::setInputAndOutputFormatParams (+0x2a): for a 10-bit HEVC
//       session, the driver sends 8-bit NV12 in the VCN input format packet
//       because the context pixel format is NV12 (and its x420 branch leaves
//       the packing format at 0). The patch uses the 10-bit SPS flag at
//       [rbx+42Ch] (already used for the output packet) to set 10-bit and P010
//       for YUV HEVC while leaving 8-bit HEVC, H.264 and RGB unchanged. The
//       two rip-relative vmovsd loads stay at the same offsets.
//    b) AVDVcn3HevcEncDataProcessor::setupDeblocking (+0x83): for 10-bit HEVC,
//       AppleGVAHEVCEncoder sets slice_cr_qp_offset = -3 in the slice header,
//       which the driver writes into the bitstream, but setupDeblocking only
//       copies pps_cb/cr_qp_offset (0, 0) into the VCN deblocking packet. The
//       patch adds the slice's cb/cr QP offsets to the picture's before
//       sending the packet, as Mesa does (0 + 0 for 8-bit).
//
// 5. llrc (low-latency H.264 for chosen apps; off unless --llrc)
//    Apps that do real-time video (Chrome's WebRTC, Discord, WhatsApp) ask
//    VideoToolbox for EnableLowLatencyRateControl. On the Mac Pro / iMac Pro
//    board-ids VideoProcessing says the hardware cannot do it, and AppleGVA's
//    low-latency path has Intel back-ends only, so the session fails with
//    -12902 and the app encodes in software. The plain hardware encoder works,
//    but its rate control is AppleGVA's own per-frame QP: a lower target takes
//    more than 5 s to reach, and below about 1 Mbit/s at 720p it overshoots.
//    a) client, in each process of an app on the list (VideoToolbox and
//       VideoProcessing, 26.7.3):
//       VideoToolbox, the encoder specification reader: the load of
//       kVTVideoEncoderSpecification_EnableLowLatencyRateControl becomes a
//       short jump to the store of the flag, so it follows RequiredLowLatency
//       only:   lea rax, [rip+X]   48 8D 05 ..  ->  jmp +43h   EB 43
//       VideoProcessing, VCPRateControlSessionCreate: the jz after the
//       "does the specification have EnableLowLatencyRateControl" test
//       becomes a jmp to the same target (the "no" side):
//               jz +1Fh   74 1F  ->  jmp +1Fh   EB 1F
//       The app then gets h264.gva, the plain hardware encoder. Safari's
//       RequiredLowLatency is unchanged (software rtvc).
//    b) service, in the VTEncoderXPCService whose responsible process (the
//       app it was started for; launchd starts one per client process) is an
//       app on the list (AppleGVA and AMDRadeonVADriver2, 26.7.3):
//       AppleGVA's AMD2 H.264 "fill RC config" callback (sub_7FFA0C629B44,
//       called once per frame through builder+0x118 with rbx = the builder)
//       hardcodes rate control "none" and passes only its per-frame QP; the
//       target bitrate and frame rate never reach the driver. Its entry
//       becomes a jmp to cave A (AppleGVA's header slack), which does what the
//       original does and then, for a Branch_Encoder1_AMD2 encoder (the
//       normal H.264 session; checked by the low 32 bits of its vtable
//       pointer, because Branch_Encoder2_VCE shares this callback with another
//       layout) whose target is 10 kbit/s..1 Gbit/s and whose frame rate is
//       1..240, asks for CBR: target and peak = the session's AverageBitRate
//       (encoder + 0x1EF324), frame rate (float at + 0x1EF328, rounded), a VBV
//       of one frame, initial level 64/64, QP 10..51, HRD on.
//       The driver's AVDVcn3AvcEncDataProcessor vtable slot +0xA0
//       (setupHwRateControlParam) points to cave B (the driver's header
//       slack). With CBR asked for, cave B sets the per-picture QP (30) and
//       turns filler data off (both are stale heap values in that mode), and
//       when the target differs from the stored layer-init target it takes
//       the full path and clears the encoder's "packets sent" flag, so the
//       rate control session and layer init packets go out again. Then it
//       jumps to the original function. Without CBR (any other session) it
//       goes straight to the original.
//       Order: both caves, then the slot, then the jump. Until the jump is
//       written cave A is never reached and cave B sees no CBR request.
//    Measured in a test process with the same bytes (720p30 noisy content):
//    the target is reached within 0.5 s of a change; at 2 Mbit/s the largest
//    frame is 1.19x the average (2.61x before); latency unchanged.
// 6. widedec (AMDRadeonVADriver2, HEVC decode; off unless --widedec)
//    Two sites in the driver's __text, inside VTDecoderXPCService:
//    a) AvdCapability::checkCapabilityList refuses an HEVC decode context wider
//       than 4096, unless the process set the "internal app" flag (+0xB378):
//       then the limit is the second one of the hardware's table, 8192 on
//       Navi 1x and Navi 2x and 4096 on older cards. The jump to the 4096 check
//       becomes a nop, so everybody gets the second limit. The checks after it
//       stay: at most 4320 high, at most 8192x4320 pixels, at least 64x64.
//           cmp byte [rbx+0B378h], 1 ; jne check_4096   0F 85 rel32
//       ->  cmp byte [rbx+0B378h], 1 ; nop              66 0F 1F 44 00 00
//       The width limit and this change were found by wh0ami7 (MIT, see
//       NOTICE.md).
//    b) AvdVcnHevcDecDataProcessor::CalculateDPBSize sizes the buffer of
//       reference pictures. For 10 bits it computes, in 32 bits,
//       (w64 * n * h64 * 9) >> 2, where w64 and h64 are the picture size rounded
//       up to 64 and n is the number of pictures plus one. The product passes
//       2^32 from n = 14 at 8192x4320: the driver would then allocate a
//       fraction of what the video engine writes (289 MB instead of 1.36 GB for
//       16 pictures and one more). Up to 4096 wide no valid stream gets there.
//       The same four instructions in another order divide before they
//       multiply by n. w64 * h64 is a multiple of 4096, so the result is the
//       same whenever the original did not overflow:
//           imul eax, ecx ; imul eax, edx ; lea eax, [rax+rax*8] ; shr eax, 2
//       ->  imul eax, edx ; lea eax, [rax+rax*8] ; shr eax, 2 ; imul eax, ecx
//    b is written before a and undone after it: a session wider than 4096
//    never starts without it.
#include "patches.h"

#include <mach-o/loader.h>
#include <stdio.h>
#include <string.h>
#include "controls_template.h"

const char* const kPresetImage =
    "/System/Library/Extensions/AMDRadeonVADriver2.bundle/Contents/MacOS/"
    "AMDRadeonVADriver2";
// The site's bytes per build (the jz distance differs on Sonoma). Same code in
// every build: VAUveEncoder::EncodePicture reads the preset from +0xA0 and,
// when it is not 0, stores it in the frame parameters (+0x30) and sets the flag
// that appends the preset packet (compared in Hex-Rays against 26.7.3).
static const PresetBuild kPresetBuilds[] = {
    {"26.7.4 (25G429), 26.7.5 (25G450)",
     "888CDD0A-D948-3FA0-94F4-46D6B4CB01CA",
     // 26.7.4 final: same driver code as 25G422 and 26.7.3 (all 2760 functions
     // identical); the sites sit at the same offsets in __text
     {0x8b, 0x83, 0xa0, 0x00, 0x00, 0x00,        // mov eax, [rbx+0A0h]
      0x85, 0xc0,                                // test eax, eax
      0x74, 0x11,                                // jz +11h
      0x48, 0x8b, 0x8b, 0x58, 0x04, 0x00, 0x00,  // mov rcx, [rbx+458h]
      0x89, 0x41, 0x30}},                        // mov [rcx+30h], eax
    {"26.7.4 (25G422)",
     "F7D8F584-9EC1-39DB-857C-769697294957",
     // 26.7.4: same driver code as 26.7.3 (all 2760 functions identical; only a
     // build path in __cstring differs)
     {0x8b, 0x83, 0xa0, 0x00, 0x00, 0x00,        // mov eax, [rbx+0A0h]
      0x85, 0xc0,                                // test eax, eax
      0x74, 0x11,                                // jz +11h
      0x48, 0x8b, 0x8b, 0x58, 0x04, 0x00, 0x00,  // mov rcx, [rbx+458h]
      0x89, 0x41, 0x30}},                        // mov [rcx+30h], eax
    {"26.7.3 (25G342)",
     "1181E2CA-31B3-3DF0-90E2-3AE70552D753",
     {0x8b, 0x83, 0xa0, 0x00, 0x00, 0x00,        // mov eax, [rbx+0A0h]
      0x85, 0xc0,                                // test eax, eax
      0x74, 0x11,                                // jz +11h
      0x48, 0x8b, 0x8b, 0x58, 0x04, 0x00, 0x00,  // mov rcx, [rbx+458h]
      0x89, 0x41, 0x30}},                        // mov [rcx+30h], eax
    {"15.8.4 (24H326), 15.8.5 (24H350)",
     "942B1F75-A90A-3C92-A5B6-FA125FBB6AB4",
     // same driver code as 15.8.3 (all 2760 functions identical; only a build
     // path in __cstring differs), at the same address
     {0x8b, 0x83, 0xa0, 0x00, 0x00, 0x00, 0x85, 0xc0, 0x74, 0x11,
      0x48, 0x8b, 0x8b, 0x58, 0x04, 0x00, 0x00, 0x89, 0x41, 0x30}},
    {"15.8.2 (24H232), 15.8.3 (24H241)",
     "5D90FED3-BCBF-3475-9F4B-8FC00026D3AB",
     {0x8b, 0x83, 0xa0, 0x00, 0x00, 0x00, 0x85, 0xc0, 0x74, 0x11,
      0x48, 0x8b, 0x8b, 0x58, 0x04, 0x00, 0x00, 0x89, 0x41, 0x30}},
    {"14.8.9 (23J631), 14.8.10 (23J643)",
     "C637BF67-BF58-39FE-937A-827486BE9BFB",
     {0x8b, 0x83, 0xa0, 0x00, 0x00, 0x00, 0x85, 0xc0, 0x74, 0x0f,
      0x48, 0x8b, 0x8b, 0x58, 0x04, 0x00, 0x00, 0x89, 0x41, 0x30}},
};
const PresetBuild* preset_build(const char* uuid) {
  for (size_t i = 0; i < sizeof(kPresetBuilds) / sizeof(kPresetBuilds[0]); i++)
    if (!strcmp(kPresetBuilds[i].uuid, uuid)) return &kPresetBuilds[i];
  return NULL;
}
void build_preset(uint8_t out[kPresetLen], uint32_t op) {
  out[0] = 0xb8;  // mov eax, imm32
  memcpy(out + 1, &op, 4);
  out[5] = 0x90;  // nop
}

int is_preset_patched(const uint8_t cur[kPresetLen]) {
  uint32_t op;
  memcpy(&op, cur + 1, 4);
  return cur[0] == 0xb8 && cur[5] == 0x90 &&
         (op == kPresetSpeed || op == kPresetBalance || op == kPresetQuality);
}

const char* const kWideImage =
    "/System/Library/Video/Plug-Ins/AppleGVAHEVCEncoder.bundle/Contents/MacOS/"
    "AppleGVAHEVCEncoder";
// The call site's bytes per build: selector load and argument copy for
// dispatchThreadgroups:threadsPerThreadgroup: in -[MetalFrameStatisticsContext
// execute:prevBuffer:syncMode:]. Only the selector reference and the two kept
// register moves differ; the argument copy and its stack offsets are the same
// in every build. The Metal kernel (frameStats16x16Tex) uses only
// thread_position_in_grid in all of them.
static const WideBuild kWideBuilds[] = {
    {"26.7.4 (25G429), 26.7.5 (25G450)",
     "E64B9957-1F58-3134-94D3-A16B74AB2C03",  // site 0x13601, cave 0xE78
     // 26.7.4 final: every section byte-identical to 25G422 and 26.7.3; only
     // the load commands (LC_UUID, LC_BUILD_VERSION) and the signature differ
     {0x48, 0x8b, 0x35, 0xb8, 0x1f, 0x02, 0x00, 0x48, 0x8b, 0x45, 0xa8, 0x48,
      0x89, 0x44, 0x24, 0x28, 0x0f, 0x10, 0x45, 0x98, 0x0f, 0x11, 0x44, 0x24,
      0x18, 0x48, 0x8b, 0x45, 0x90, 0x48, 0x89, 0x44, 0x24, 0x10, 0x0f, 0x10,
      0x45, 0x80, 0x0f, 0x11, 0x04, 0x24, 0x49, 0x89, 0xdd, 0x48, 0x89, 0xdf}},
    {"26.7.4 (25G422)",
     "01F6B94A-A77D-3549-B18B-CBA81F4630B3",  // site 0x13601, cave 0xE78
     // __TEXT and __DATA byte-identical to 26.7.3; only LC_UUID, the SDK in
     // LC_BUILD_VERSION and the signature differ
     {0x48, 0x8b, 0x35, 0xb8, 0x1f, 0x02, 0x00, 0x48, 0x8b, 0x45, 0xa8, 0x48,
      0x89, 0x44, 0x24, 0x28, 0x0f, 0x10, 0x45, 0x98, 0x0f, 0x11, 0x44, 0x24,
      0x18, 0x48, 0x8b, 0x45, 0x90, 0x48, 0x89, 0x44, 0x24, 0x10, 0x0f, 0x10,
      0x45, 0x80, 0x0f, 0x11, 0x04, 0x24, 0x49, 0x89, 0xdd, 0x48, 0x89, 0xdf}},
    {"26.7.3 (25G342)",
     "D2B848E1-ACD9-396B-8948-0882C65F601F",  // site 0x13601, cave 0xE78
     {0x48, 0x8b, 0x35, 0xb8, 0x1f, 0x02,
      0x00,  //  0: mov rsi,
             //  selRef_dispatchThreadgroups_threadsPerThreadgroup_
      0x48, 0x8b, 0x45, 0xa8,  //  7: mov rax, [rbp-58h] threadsPerThreadgroup.z
      0x48, 0x89, 0x44, 0x24, 0x28,  // 11: mov [rsp+28h], rax
      0x0f, 0x10, 0x45, 0x98,        // 16: movups xmm0, [rbp-68h]
                                     // threadsPerThreadgroup.x/.y
      0x0f, 0x11, 0x44, 0x24, 0x18,  // 20: movups [rsp+18h], xmm0
      0x48, 0x8b, 0x45, 0x90,        // 25: mov rax, [rbp-70h] numThreadgroups.z
      0x48, 0x89, 0x44, 0x24, 0x10,  // 29: mov [rsp+10h], rax
      0x0f, 0x10, 0x45, 0x80,        // 34: movups xmm0, [rbp-80h]
                                     // numThreadgroups.x/.y
      0x0f, 0x11, 0x04, 0x24,        // 38: movups [rsp], xmm0
      0x49, 0x89, 0xdd,              // 42: mov r13, rbx              (kept)
      0x48, 0x89, 0xdf}},            // 45: mov rdi, rbx              (kept)
    {"15.8.4 (24H326), 15.8.5 (24H350)",
     "BD9B4E83-2270-3E43-8187-C83BB3C7E50C",  // site 0x13780, cave 0xE78
     // every section byte-identical to 15.8.3; only the load commands and the
     // signature differ
     {0x48, 0x8b, 0x35, 0x41, 0x1e, 0x02, 0x00, 0x48, 0x8b, 0x45, 0xa8, 0x48,
      0x89, 0x44, 0x24, 0x28, 0x0f, 0x10, 0x45, 0x98, 0x0f, 0x11, 0x44, 0x24,
      0x18, 0x48, 0x8b, 0x45, 0x90, 0x48, 0x89, 0x44, 0x24, 0x10, 0x0f, 0x10,
      0x45, 0x80, 0x0f, 0x11, 0x04, 0x24, 0x49, 0x89, 0xdd, 0x48, 0x89, 0xdf}},
    {"15.8.2 (24H232), 15.8.3 (24H241)",
     "FD24EB7C-0B0E-3438-A43B-133E93E94EFA",  // site 0x13780, cave 0xE78
     {0x48, 0x8b, 0x35, 0x41, 0x1e, 0x02, 0x00, 0x48, 0x8b, 0x45, 0xa8, 0x48,
      0x89, 0x44, 0x24, 0x28, 0x0f, 0x10, 0x45, 0x98, 0x0f, 0x11, 0x44, 0x24,
      0x18, 0x48, 0x8b, 0x45, 0x90, 0x48, 0x89, 0x44, 0x24, 0x10, 0x0f, 0x10,
      0x45, 0x80, 0x0f, 0x11, 0x04, 0x24, 0x49, 0x89, 0xdd, 0x48, 0x89, 0xdf}},
    {"14.8.9 (23J631), 14.8.10 (23J643)",
     "0FD1FA9F-5DF9-3E5F-A316-21AF738EBBAD",  // site 0x142CA, cave 0xEC8
     {0x48, 0x8b, 0x35, 0x77, 0x22, 0x02, 0x00, 0x48, 0x8b, 0x45, 0xa8, 0x48,
      0x89, 0x44, 0x24, 0x28, 0x0f, 0x10, 0x45, 0x98, 0x0f, 0x11, 0x44, 0x24,
      0x18, 0x48, 0x8b, 0x45, 0x90, 0x48, 0x89, 0x44, 0x24, 0x10, 0x0f, 0x10,
      0x45, 0x80, 0x0f, 0x11, 0x04, 0x24, 0x4d, 0x89, 0xe7,  // 42: mov r15, r12
                                                             // (kept)
      0x4c, 0x89, 0xe7}},  // 45: mov rdi, r12              (kept)
};
const WideBuild* wide_build(const char* uuid) {
  for (size_t i = 0; i < sizeof(kWideBuilds) / sizeof(kWideBuilds[0]); i++)
    if (!strcmp(kWideBuilds[i].uuid, uuid)) return &kWideBuilds[i];
  return NULL;
}
static void put32(uint8_t* p, int64_t v) {
  int32_t x = (int32_t)v;
  memcpy(p, &x, 4);
}

void build_wide(const WideBuild* b, uint8_t outCall[kWideCallLen],
                uint8_t outCave[kWideCaveLen], uint64_t callVm,
                uint64_t caveVm) {
  int32_t selDisp;
  memcpy(&selDisp, b->find + 3, 4);
  int64_t selVm = (int64_t)callVm + 7 + selDisp;

  // call site: the original argument copy (position independent), then jmp cave
  memcpy(outCall, b->find + 7, 35);
  outCall[35] = 0xe9;
  put32(outCall + 36, (int64_t)caveVm - (int64_t)(callVm + 40));
  outCall[40] = 0x90;
  outCall[41] = 0x90;

  static const uint8_t cave[44] = {
      0x8b, 0x44, 0x24,
      0x18,  //  0: mov eax, [rsp+18h]      t = threadsPerThreadgroup.x
      0x6a, 0x01, 0x59,  //  4: push 1; pop rcx         g = 1
      0x3d, 0x00, 0x01,
      0x00, 0x00,        //  7: L: cmp eax, 256
      0x76, 0x10,        // 12: jbe D (30)
      0xa8, 0x01,        // 14: test al, 1
      0x75, 0x06,        // 16: jnz F (24)
      0xd1, 0xe8,        // 18: shr eax, 1
      0x01, 0xc9,        // 20: add ecx, ecx
      0xeb, 0xef,        // 22: jmp L (7)
      0x0f, 0xaf, 0xc8,  // 24: F: imul ecx, eax
      0x6a, 0x01, 0x58,  // 27: push 1; pop rax         t = 1
      0x48, 0x89, 0x44,
      0x24, 0x18,  // 30: D: mov [rsp+18h], rax   threadsPerThreadgroup.x = t
      0x48, 0x0f, 0xaf,
      0x0c, 0x24,  // 35: imul rcx, [rsp]
      0x48, 0x89, 0x0c,
      0x24,  // 40: mov [rsp], rcx          numThreadgroups.x *= g
  };
  memcpy(outCave, cave, sizeof(cave));
  outCave[44] = 0x48;
  outCave[45] = 0x8b;
  outCave[46] = 0x35;  // 44: mov rsi, [rip+disp]  (the selector)
  put32(outCave + 47, selVm - (int64_t)(caveVm + 51));
  outCave[51] = 0xe9;  // 51: jmp back to the kept mov r13, rbx
  put32(outCave + 52,
        (int64_t)(callVm + kWideCallLen) - (int64_t)(caveVm + 56));
}

const char* const kCcImage =
    "/System/Library/PrivateFrameworks/VideoProcessing.framework/Versions/A/"
    "VideoProcessing";
// AirPlayXPCHelper is the AirPlay sender's video encoder host: for an extended
// display or mirroring it asks VCPCompressionSessionCreate for usage 42, and
// on a MacPro7,1 / iMacPro1,1 board-id site E sends that to the T2 ("No
// bridgeOS device available", err -18, black screen on the receiver).
// (From Izzy's vcn-video-decoders, VCNEncodeFix 1.5.1.)
const char* const kCcTargets[] = {"/usr/libexec/ContinuityCaptureAgent",
                                  "/usr/libexec/avconferenced",
                                  "/usr/libexec/AirPlayXPCHelper", NULL};
// Per build, read in IDA (call targets resolved on 26.7.3 in a live process):
// K = VCPDec's decoder creation, from the load of
//     kVTVideoDecoderSpecification_Usage to the CFDictionaryAddValue call;
// A = the same function before VTDecompressionSessionCreateWithOptions, from
//     the codec load to the CFDictionaryContainsKey call of the removal;
// B = VCPDecompressionSessionSetProperty, from the FaceZoom CFStringCompare to
//     the codec-check jump, and B's target = Apple's DecoderUsage check in the
//     same function (load of the same key, CFStringCompare, jnz to the
//     forwarding path);
// E = the whole board-id check that VCPCompressionSessionCreate and
//     VCPCodecCopyProperties call for usage 42 (no symbol; its two board-id
//     CFStrings, BridgeEncode and the calls checked on 26.7.3 in a live
//     process, tests/cc_test.c).
const char kCcSiteName[kCcSites + 1] = "KABE";
// clang-format off: one entry per build, laid out by hand (a new entry makes
// clang-format reflow the whole table)
static const CcBuild kCcBuilds[] = {
    {"26.7.2 (25G332), 26.7.3 (25G342)",
     "3EE0D5DE-F382-3E55-B793-03DCA33EB76E",
     {{40,                                         // K at 0x7FF912FB4500
       {0x48, 0x8b, 0x05, 0xe9, 0x1a, 0xe2, 0x2e,  // mov rax, Usage@GOT
        0x48, 0x8b, 0x00,                          // mov rax, [rax]
        0x48, 0x89, 0x85, 0x38, 0xff, 0xff, 0xff,  // mov [rbp-0C8h], rax
        0x48, 0x85, 0xdb,                          // test rbx, rbx
        0x74, 0x1a,                                // jz
        0x4c, 0x89, 0xff,                          // mov rdi, r15 (the spec)
        0x48, 0x8b, 0xb5, 0x38, 0xff, 0xff, 0xff,  // mov rsi, [rbp-0C8h]
        0x48, 0x89, 0xda,                          // mov rdx, rbx
        0xe8, 0xda, 0x96, 0x24, 0x00},             // call CFDictionaryAddValue
       0,
       0,
       0,
       0,
       {0}},
      {125,  // A at 0x7FF912FB5E79
       {
           0x48, 0x8b, 0x85, 0x78, 0xff, 0xff, 0xff,  // mov rax, [rbp-88h]
           0x8b, 0x40, 0x18,              // mov eax, [rax+18h] codec
           0x45, 0x31, 0xed,              // xor r13d, r13d
           0x3d, 0x30, 0x63, 0x76, 0x68,  // cmp eax, 68766330h
           0x7f, 0x1b,                    // jg
           0x3d, 0x67, 0x76, 0x74, 0x66, 0x7f, 0x2b, 0x3d, 0x68, 0x73, 0x69,
           0x64, 0x0f, 0x84, 0x81, 0x00, 0x00, 0x00, 0x3d, 0x31, 0x68, 0x76,
           0x64, 0x75, 0x37, 0xeb, 0x78, 0x3d, 0x30, 0x68, 0x64, 0x71, 0x7f,
           0x20, 0x3d, 0x31, 0x63, 0x76, 0x68, 0x74, 0x6a, 0x3d, 0x63, 0x76,
           0x68, 0x6f, 0x75, 0x20, 0xeb, 0x61, 0x3d, 0x68, 0x76, 0x74, 0x66,
           0x74, 0x5a, 0x3d, 0x70, 0x76, 0x74, 0x66, 0x75, 0x10, 0xeb, 0x51,
           0x3d, 0x31, 0x68, 0x64, 0x71, 0x74, 0x4a, 0x3d, 0x63, 0x76, 0x68,
           0x71, 0x74, 0x43,                          // the other HEVC codecs
           0xe8, 0x37, 0x76, 0x00, 0x00,              // call (board-id check)
           0x83, 0xf8, 0x01,                          // cmp eax, 1
           0x75, 0x36,                                // jnz (no removal)
           0x4c, 0x89, 0xff,                          // removal: mov rdi, r15
           0x48, 0x8b, 0xb5, 0x38, 0xff, 0xff, 0xff,  // mov rsi, [rbp-0C8h]
           0xe8, 0x18, 0x7d, 0x24, 0x00},  // call CFDictionaryContainsKey
       13,
       7,
       0x6e,
       0,
       {0}},
      {31,                                   // B at 0x7FF912FBD635
       {0xe8, 0x9a, 0x06, 0x24, 0x00,        // call CFStringCompare (FaceZoom)
        0x48, 0x85, 0xc0,                    // test rax, rax
        0x0f, 0x84, 0xad, 0x00, 0x00, 0x00,  // jz FaceZoom
        0x80, 0x7b, 0x60, 0x00,              // cmp byte [rbx+60h], 0
        0x0f, 0x84, 0xf4, 0x00, 0x00, 0x00,  // jz codec checks
        0x48, 0x8d, 0x35, 0x7c, 0xf8, 0xe1,
        0x2e},  // lea rsi, ... (forwarding path)
       14,
       10,
       0x24c,
       kCcTgtLen,                                  // target 0x7FF912FBD881
       {0x48, 0x8b, 0x05, 0x68, 0x87, 0xe1, 0x2e,  // mov rax, Usage@GOT
        0x48, 0x8b, 0x30,                          // mov rsi, [rax]
        0x45, 0x31, 0xff,                          // xor r15d, r15d
        0x4c, 0x89, 0xe7,                          // mov rdi, r12 (the key)
        0x31, 0xd2,                                // xor edx, edx
        0xe8, 0x3c, 0x04, 0x24, 0x00,              // call CFStringCompare
        0x48, 0x85, 0xc0,                          // test rax, rax
        0x0f, 0x85, 0xac, 0xfd, 0xff, 0xff}},      // jnz forwarding path
      {160,                                        // E at 0x7FF912FA024D
       {0x55,                                      // +0x00 push rbp
        0x48, 0x89, 0xe5,                          // +0x01 mov rbp, rsp
        0x53,                                      // +0x04 push rbx
        0x50,                                      // +0x05 push rax
        0xe8, 0x4c, 0xff, 0xff, 0xff,  // +0x06 call the board-id read
        0x48, 0x85, 0xc0,              // +0x0b test rax, rax
        0x74, 0x37,                    // +0x0e jz +0x47
        0x48, 0x89, 0xc3,              // +0x10 mov rbx, rax
        0x48, 0x8d, 0x35, 0x29, 0xc2, 0xe3,
        0x2e,                          // +0x13 lea rsi, Mac-7BA5B2D9E42DDD94
        0x48, 0x89, 0xc7,              // +0x1a mov rdi, rax
        0x31, 0xd2,                    // +0x1d xor edx, edx
        0xe8, 0x63, 0xda, 0x25, 0x00,  // +0x1f call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x24 test rax, rax
        0x74, 0x4d,                    // +0x27 jz +0x76
        0x48, 0x8d, 0x35, 0x33, 0xc2, 0xe3,
        0x2e,                          // +0x29 lea rsi, Mac-27AD2F918AE68F61
        0x48, 0x89, 0xdf,              // +0x30 mov rdi, rbx
        0x31, 0xd2,                    // +0x33 xor edx, edx
        0xe8, 0x4d, 0xda, 0x25, 0x00,  // +0x35 call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x3a test rax, rax
        0x74, 0x37,                    // +0x3d jz +0x76
        0x48, 0x89, 0xdf,              // +0x3f mov rdi, rbx
        0xe8, 0x10, 0xda, 0x25, 0x00,  // +0x42 call CFRelease
        0x48, 0x8d, 0x3d, 0x75, 0xcf, 0xe3,
        0x2e,  // +0x47 lea rdi, BridgeEncode
        0x48, 0x8d, 0x35, 0xee, 0xc0, 0xe3,
        0x2e,        // +0x4e lea rsi, com.apple.VideoProcessing
        0x31, 0xdb,  // +0x55 xor ebx, ebx
        0x31, 0xd2,  // +0x57 xor edx, edx
        0xe8, 0xe7, 0xd9, 0x25, 0x00,  // +0x59 call
                                       // CFPreferencesGetAppBooleanValue
        0x84, 0xc0,                    // +0x5e test al, al
        0x74, 0x1e,                    // +0x60 jz +0x80
        0xbf, 0x03, 0x00, 0x00, 0x00,  // +0x62 mov edi, 3
        0xe8, 0x27, 0xe3, 0x25, 0x00,  // +0x67 call
                                       // remote_device_copy_unique_of_type
        0x48, 0x85, 0xc0,              // +0x6c test rax, rax
        0x74, 0x18,                    // +0x6f jz +0x89
        0x48, 0x89, 0xc7,              // +0x71 mov rdi, rax
        0xeb, 0x03,                    // +0x74 jmp +0x79
        0x48, 0x89, 0xdf,              // +0x76 mov rdi, rbx
        0xe8, 0xd9, 0xd9, 0x25, 0x00,  // +0x79 call CFRelease
        0xb3, 0x01,                    // +0x7e mov bl, 1
        0x89, 0xd8,                    // +0x80 mov eax, ebx
        0x48, 0x83, 0xc4, 0x08,        // +0x82 add rsp, 8
        0x5b,                          // +0x86 pop rbx
        0x5d,                          // +0x87 pop rbp
        0xc3,                          // +0x88 retn
        0x48, 0x8d, 0x35, 0x53, 0xcf, 0xe3,
        0x2e,        // +0x89 lea rsi, Remote encode ... ignoring
        0x31, 0xdb,  // +0x90 xor ebx, ebx
        0xbf, 0x04, 0x00, 0x00, 0x00,  // +0x92 mov edi, 4
        0x31, 0xc0,                    // +0x97 xor eax, eax
        0xe8, 0x83, 0xd9, 0x25, 0x00,  // +0x99 call CFLog
        0xeb, 0xe0},                   // +0x9e jmp +0x80
       kCcEFirst,
       2,
       kCcERelease,
       0,
       {0}}}},
    {"26.7.4 (25G429), 26.7.5 (25G450)",
     "01B6EC84-BB79-3897-94A3-DB6D8773A402",
     {{40,                                         // K at 0x7FF912FBE59C
       {0x48, 0x8b, 0x05, 0x4d, 0x7a, 0xe1, 0x2e,  // mov rax, Usage@GOT
        0x48, 0x8b, 0x00,                          // mov rax, [rax]
        0x48, 0x89, 0x85, 0x38, 0xff, 0xff, 0xff,  // mov [rbp-0C8h], rax
        0x48, 0x85, 0xdb,                          // test rbx, rbx
        0x74, 0x1a,                                // jz
        0x4c, 0x89, 0xff,                          // mov rdi, r15 (the spec)
        0x48, 0x8b, 0xb5, 0x38, 0xff, 0xff, 0xff,  // mov rsi, [rbp-0C8h]
        0x48, 0x89, 0xda,                          // mov rdx, rbx
        0xe8, 0xea, 0x96, 0x24, 0x00},             // call CFDictionaryAddValue
       0,
       0,
       0,
       0,
       {0}},
      {125,  // A at 0x7FF912FBFF15
       {
           0x48, 0x8b, 0x85, 0x78, 0xff, 0xff, 0xff,  // mov rax, [rbp-88h]
           0x8b, 0x40, 0x18,              // mov eax, [rax+18h] codec
           0x45, 0x31, 0xed,              // xor r13d, r13d
           0x3d, 0x30, 0x63, 0x76, 0x68,  // cmp eax, 68766330h
           0x7f, 0x1b,                    // jg
           0x3d, 0x67, 0x76, 0x74, 0x66, 0x7f, 0x2b, 0x3d, 0x68, 0x73, 0x69,
           0x64, 0x0f, 0x84, 0x81, 0x00, 0x00, 0x00, 0x3d, 0x31, 0x68, 0x76,
           0x64, 0x75, 0x37, 0xeb, 0x78, 0x3d, 0x30, 0x68, 0x64, 0x71, 0x7f,
           0x20, 0x3d, 0x31, 0x63, 0x76, 0x68, 0x74, 0x6a, 0x3d, 0x63, 0x76,
           0x68, 0x6f, 0x75, 0x20, 0xeb, 0x61, 0x3d, 0x68, 0x76, 0x74, 0x66,
           0x74, 0x5a, 0x3d, 0x70, 0x76, 0x74, 0x66, 0x75, 0x10, 0xeb, 0x51,
           0x3d, 0x31, 0x68, 0x64, 0x71, 0x74, 0x4a, 0x3d, 0x63, 0x76, 0x68,
           0x71, 0x74, 0x43,                          // the other HEVC codecs
           0xe8, 0x37, 0x76, 0x00, 0x00,              // call (board-id check)
           0x83, 0xf8, 0x01,                          // cmp eax, 1
           0x75, 0x36,                                // jnz (no removal)
           0x4c, 0x89, 0xff,                          // removal: mov rdi, r15
           0x48, 0x8b, 0xb5, 0x38, 0xff, 0xff, 0xff,  // mov rsi, [rbp-0C8h]
           0xe8, 0x28, 0x7d, 0x24, 0x00},  // call CFDictionaryContainsKey
       13,
       7,
       0x6e,
       0,
       {0}},
      {31,                                   // B at 0x7FF912FC76D1
       {0xe8, 0xaa, 0x06, 0x24, 0x00,        // call CFStringCompare (FaceZoom)
        0x48, 0x85, 0xc0,                    // test rax, rax
        0x0f, 0x84, 0xad, 0x00, 0x00, 0x00,  // jz FaceZoom
        0x80, 0x7b, 0x60, 0x00,              // cmp byte [rbx+60h], 0
        0x0f, 0x84, 0xf4, 0x00, 0x00, 0x00,  // jz codec checks
        0x48, 0x8d, 0x35, 0xe0, 0x57, 0xe1,
        0x2e},  // lea rsi, ... (forwarding path)
       14,
       10,
       0x24c,
       kCcTgtLen,                                  // target 0x7FF912FC791D
       {0x48, 0x8b, 0x05, 0xcc, 0xe6, 0xe0, 0x2e,  // mov rax, Usage@GOT
        0x48, 0x8b, 0x30,                          // mov rsi, [rax]
        0x45, 0x31, 0xff,                          // xor r15d, r15d
        0x4c, 0x89, 0xe7,                          // mov rdi, r12 (the key)
        0x31, 0xd2,                                // xor edx, edx
        0xe8, 0x4c, 0x04, 0x24, 0x00,              // call CFStringCompare
        0x48, 0x85, 0xc0,                          // test rax, rax
        0x0f, 0x85, 0xac, 0xfd, 0xff, 0xff}},      // jnz forwarding path
      {160,                                        // E at 0x7FF912FAA2E9
       {0x55,                                      // +0x00 push rbp
        0x48, 0x89, 0xe5,                          // +0x01 mov rbp, rsp
        0x53,                                      // +0x04 push rbx
        0x50,                                      // +0x05 push rax
        0xe8, 0x4c, 0xff, 0xff, 0xff,  // +0x06 call the board-id read
        0x48, 0x85, 0xc0,              // +0x0b test rax, rax
        0x74, 0x37,                    // +0x0e jz +0x47
        0x48, 0x89, 0xc3,              // +0x10 mov rbx, rax
        0x48, 0x8d, 0x35, 0x8d, 0x21, 0xe3,
        0x2e,                          // +0x13 lea rsi, Mac-7BA5B2D9E42DDD94
        0x48, 0x89, 0xc7,              // +0x1a mov rdi, rax
        0x31, 0xd2,                    // +0x1d xor edx, edx
        0xe8, 0x73, 0xda, 0x25, 0x00,  // +0x1f call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x24 test rax, rax
        0x74, 0x4d,                    // +0x27 jz +0x76
        0x48, 0x8d, 0x35, 0x97, 0x21, 0xe3,
        0x2e,                          // +0x29 lea rsi, Mac-27AD2F918AE68F61
        0x48, 0x89, 0xdf,              // +0x30 mov rdi, rbx
        0x31, 0xd2,                    // +0x33 xor edx, edx
        0xe8, 0x5d, 0xda, 0x25, 0x00,  // +0x35 call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x3a test rax, rax
        0x74, 0x37,                    // +0x3d jz +0x76
        0x48, 0x89, 0xdf,              // +0x3f mov rdi, rbx
        0xe8, 0x20, 0xda, 0x25, 0x00,  // +0x42 call CFRelease
        0x48, 0x8d, 0x3d, 0xd9, 0x2e, 0xe3,
        0x2e,  // +0x47 lea rdi, BridgeEncode
        0x48, 0x8d, 0x35, 0x52, 0x20, 0xe3,
        0x2e,        // +0x4e lea rsi, com.apple.VideoProcessing
        0x31, 0xdb,  // +0x55 xor ebx, ebx
        0x31, 0xd2,  // +0x57 xor edx, edx
        0xe8, 0xf7, 0xd9, 0x25, 0x00,  // +0x59 call
                                       // CFPreferencesGetAppBooleanValue
        0x84, 0xc0,                    // +0x5e test al, al
        0x74, 0x1e,                    // +0x60 jz +0x80
        0xbf, 0x03, 0x00, 0x00, 0x00,  // +0x62 mov edi, 3
        0xe8, 0x37, 0xe3, 0x25, 0x00,  // +0x67 call
                                       // remote_device_copy_unique_of_type
        0x48, 0x85, 0xc0,              // +0x6c test rax, rax
        0x74, 0x18,                    // +0x6f jz +0x89
        0x48, 0x89, 0xc7,              // +0x71 mov rdi, rax
        0xeb, 0x03,                    // +0x74 jmp +0x79
        0x48, 0x89, 0xdf,              // +0x76 mov rdi, rbx
        0xe8, 0xe9, 0xd9, 0x25, 0x00,  // +0x79 call CFRelease
        0xb3, 0x01,                    // +0x7e mov bl, 1
        0x89, 0xd8,                    // +0x80 mov eax, ebx
        0x48, 0x83, 0xc4, 0x08,        // +0x82 add rsp, 8
        0x5b,                          // +0x86 pop rbx
        0x5d,                          // +0x87 pop rbp
        0xc3,                          // +0x88 retn
        0x48, 0x8d, 0x35, 0xb7, 0x2e, 0xe3,
        0x2e,        // +0x89 lea rsi, Remote encode ... ignoring
        0x31, 0xdb,  // +0x90 xor ebx, ebx
        0xbf, 0x04, 0x00, 0x00, 0x00,  // +0x92 mov edi, 4
        0x31, 0xc0,                    // +0x97 xor eax, eax
        0xe8, 0x93, 0xd9, 0x25, 0x00,  // +0x99 call CFLog
        0xeb, 0xe0},                   // +0x9e jmp +0x80
       kCcEFirst,
       2,
       kCcERelease,
       0,
       {0}}}},
    {"15.8.4 (24H326), 15.8.5 (24H350)",
     "8631D0BE-8D53-3734-A28F-467B1D396580",
     // one function of VideoProcessing changed against 15.8.3 (it limits how
     // many items it copies out of a CFArray), and it holds no site
     {{44,  // K at 0x7FF90E45EA97
       {0x48, 0x8b, 0x05, 0xaa, 0xd3,
        0xff, 0x32,        // mov rax, Usage@GOT
        0x48, 0x8b, 0x00,  // mov rax, [rax]
        0x48, 0x89, 0x85, 0x28, 0xff,
        0xff, 0xff,        // mov [rbp-0D8h], rax
        0x48, 0x85, 0xdb,  // test rbx, rbx
        0x74, 0x1e,        // jz
        0x48, 0x8b, 0xbd, 0x70, 0xff,
        0xff, 0xff,  // mov rdi, [rbp-90h] (the spec)
        0x48, 0x8b, 0xb5, 0x28, 0xff,
        0xff, 0xff,                     // mov rsi, [rbp-0D8h]
        0x48, 0x89, 0xda,               // mov rdx, rbx
        0xe8, 0x33, 0x8b, 0x24, 0x00},  // call CFDictionaryAddValue
       0,
       0,
       0,
       0,
       {0}},
      {79,                                         // A at 0x7FF90E45FD70
       {0x48, 0x8b, 0x85, 0x78, 0xff, 0xff, 0xff,  // mov rax, [rbp-88h]
        0x8b, 0x40, 0x18,                          // mov eax, [rax+18h] codec
        0x45, 0x31, 0xed,                          // xor r13d, r13d
        0x3d, 0x67, 0x76, 0x74, 0x66,              // cmp eax, 66747667h
        0x7f, 0x10,                                // jg
        0x3d, 0x68, 0x73, 0x69, 0x64, 0x74, 0x66, 0x3d, 0x31, 0x68, 0x76, 0x64,
        0x74, 0x5f, 0xeb, 0x0e, 0x3d, 0x68, 0x76, 0x74, 0x66, 0x74, 0x56, 0x3d,
        0x31, 0x63, 0x76, 0x68, 0x74, 0x4f,        // the HEVC codecs
        0xe8, 0x27, 0x47, 0x00, 0x00,              // call (board-id check)
        0x83, 0xf8, 0x01,                          // cmp eax, 1
        0x75, 0x42,                                // jnz (no removal)
        0x48, 0x8b, 0xbd, 0x70, 0xff, 0xff, 0xff,  // removal: mov rdi,
                                                   // [rbp-90h]
        0x48, 0x8b, 0xb5, 0x28, 0xff, 0xff, 0xff,  // mov rsi, [rbp-0D8h]
        0xe8, 0x43, 0x78, 0x24, 0x00},  // call CFDictionaryContainsKey
       13,
       7,
       0x3c,
       0,
       {0}},
      {24,                                   // B at 0x7FF90E4645E6
       {0xe8, 0xd7, 0x30, 0x24, 0x00,        // call CFStringCompare (FaceZoom)
        0x48, 0x85, 0xc0,                    // test rax, rax
        0x74, 0x7f,                          // jz FaceZoom
        0x80, 0x7b, 0x50, 0x00,              // cmp byte [rbx+50h], 0
        0x0f, 0x84, 0xc6, 0x00, 0x00, 0x00,  // jz codec checks
        0x48, 0x8b, 0x7b, 0x10},             // mov rdi, [rbx+10h] (forwarding)
       10,
       10,
       0x120,
       kCcTgtLen,                                  // target 0x7FF90E464706
       {0x48, 0x8b, 0x05, 0x3b, 0x77, 0xff, 0x32,  // mov rax, Usage@GOT
        0x48, 0x8b, 0x30,                          // mov rsi, [rax]
        0x45, 0x31, 0xe4,                          // xor r12d, r12d
        0x4c, 0x89, 0xff,                          // mov rdi, r15 (the key)
        0x31, 0xd2,                                // xor edx, edx
        0xe8, 0xa5, 0x2f, 0x24, 0x00,              // call CFStringCompare
        0x48, 0x85, 0xc0,                          // test rax, rax
        0x0f, 0x85, 0xd4, 0xfe, 0xff, 0xff}},      // jnz forwarding path
      {160,                                        // E at 0x7FF90E44EC39
       {0x55,                                      // +0x00 push rbp
        0x48, 0x89, 0xe5,                          // +0x01 mov rbp, rsp
        0x53,                                      // +0x04 push rbx
        0x50,                                      // +0x05 push rax
        0xe8, 0x4c, 0xff, 0xff, 0xff,  // +0x06 call the board-id read
        0x48, 0x85, 0xc0,              // +0x0b test rax, rax
        0x74, 0x37,                    // +0x0e jz +0x47
        0x48, 0x89, 0xc3,              // +0x10 mov rbx, rax
        0x48, 0x8d, 0x35, 0x4d, 0x11, 0x01,
        0x33,                          // +0x13 lea rsi, Mac-7BA5B2D9E42DDD94
        0x48, 0x89, 0xc7,              // +0x1a mov rdi, rax
        0x31, 0xd2,                    // +0x1d xor edx, edx
        0xe8, 0x65, 0x8a, 0x25, 0x00,  // +0x1f call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x24 test rax, rax
        0x74, 0x4d,                    // +0x27 jz +0x76
        0x48, 0x8d, 0x35, 0x57, 0x11, 0x01,
        0x33,                          // +0x29 lea rsi, Mac-27AD2F918AE68F61
        0x48, 0x89, 0xdf,              // +0x30 mov rdi, rbx
        0x31, 0xd2,                    // +0x33 xor edx, edx
        0xe8, 0x4f, 0x8a, 0x25, 0x00,  // +0x35 call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x3a test rax, rax
        0x74, 0x37,                    // +0x3d jz +0x76
        0x48, 0x89, 0xdf,              // +0x3f mov rdi, rbx
        0xe8, 0x12, 0x8a, 0x25, 0x00,  // +0x42 call CFRelease
        0x48, 0x8d, 0x3d, 0x39, 0x19, 0x01,
        0x33,  // +0x47 lea rdi, BridgeEncode
        0x48, 0x8d, 0x35, 0x12, 0x10, 0x01,
        0x33,        // +0x4e lea rsi, com.apple.VideoProcessing
        0x31, 0xdb,  // +0x55 xor ebx, ebx
        0x31, 0xd2,  // +0x57 xor edx, edx
        0xe8, 0xe9, 0x89, 0x25, 0x00,  // +0x59 call
                                       // CFPreferencesGetAppBooleanValue
        0x84, 0xc0,                    // +0x5e test al, al
        0x74, 0x1e,                    // +0x60 jz +0x80
        0xbf, 0x03, 0x00, 0x00, 0x00,  // +0x62 mov edi, 3
        0xe8, 0xf1, 0x91, 0x25, 0x00,  // +0x67 call
                                       // remote_device_copy_unique_of_type
        0x48, 0x85, 0xc0,              // +0x6c test rax, rax
        0x74, 0x18,                    // +0x6f jz +0x89
        0x48, 0x89, 0xc7,              // +0x71 mov rdi, rax
        0xeb, 0x03,                    // +0x74 jmp +0x79
        0x48, 0x89, 0xdf,              // +0x76 mov rdi, rbx
        0xe8, 0xdb, 0x89, 0x25, 0x00,  // +0x79 call CFRelease
        0xb3, 0x01,                    // +0x7e mov bl, 1
        0x89, 0xd8,                    // +0x80 mov eax, ebx
        0x48, 0x83, 0xc4, 0x08,        // +0x82 add rsp, 8
        0x5b,                          // +0x86 pop rbx
        0x5d,                          // +0x87 pop rbp
        0xc3,                          // +0x88 retn
        0x48, 0x8d, 0x35, 0x17, 0x19, 0x01,
        0x33,        // +0x89 lea rsi, Remote encode ... ignoring
        0x31, 0xdb,  // +0x90 xor ebx, ebx
        0xbf, 0x04, 0x00, 0x00, 0x00,  // +0x92 mov edi, 4
        0x31, 0xc0,                    // +0x97 xor eax, eax
        0xe8, 0x85, 0x89, 0x25, 0x00,  // +0x99 call CFLog
        0xeb, 0xe0},                   // +0x9e jmp +0x80
       kCcEFirst,
       2,
       kCcERelease,
       0,
       {0}}}},
    {"15.8.2 (24H232) and 15.8.3 (24H241)",
     "7B6360AC-5775-3F01-B253-5F199DD57F7C",
     {{44,  // K at 0x7FF90E44CA4B
       {0x48, 0x8b, 0x05, 0xf6, 0xe3,
        0x00, 0x33,        // mov rax, Usage@GOT
        0x48, 0x8b, 0x00,  // mov rax, [rax]
        0x48, 0x89, 0x85, 0x28, 0xff,
        0xff, 0xff,        // mov [rbp-0D8h], rax
        0x48, 0x85, 0xdb,  // test rbx, rbx
        0x74, 0x1e,        // jz
        0x48, 0x8b, 0xbd, 0x70, 0xff,
        0xff, 0xff,  // mov rdi, [rbp-90h] (the spec)
        0x48, 0x8b, 0xb5, 0x28, 0xff,
        0xff, 0xff,                     // mov rsi, [rbp-0D8h]
        0x48, 0x89, 0xda,               // mov rdx, rbx
        0xe8, 0x2f, 0x8b, 0x24, 0x00},  // call CFDictionaryAddValue
       0,
       0,
       0,
       0,
       {0}},
      {79,                                         // A at 0x7FF90E44DD24
       {0x48, 0x8b, 0x85, 0x78, 0xff, 0xff, 0xff,  // mov rax, [rbp-88h]
        0x8b, 0x40, 0x18,                          // mov eax, [rax+18h] codec
        0x45, 0x31, 0xed,                          // xor r13d, r13d
        0x3d, 0x67, 0x76, 0x74, 0x66,              // cmp eax, 66747667h
        0x7f, 0x10,                                // jg
        0x3d, 0x68, 0x73, 0x69, 0x64, 0x74, 0x66, 0x3d, 0x31, 0x68, 0x76, 0x64,
        0x74, 0x5f, 0xeb, 0x0e, 0x3d, 0x68, 0x76, 0x74, 0x66, 0x74, 0x56, 0x3d,
        0x31, 0x63, 0x76, 0x68, 0x74, 0x4f,        // the HEVC codecs
        0xe8, 0x27, 0x47, 0x00, 0x00,              // call (board-id check)
        0x83, 0xf8, 0x01,                          // cmp eax, 1
        0x75, 0x42,                                // jnz (no removal)
        0x48, 0x8b, 0xbd, 0x70, 0xff, 0xff, 0xff,  // removal: mov rdi,
                                                   // [rbp-90h]
        0x48, 0x8b, 0xb5, 0x28, 0xff, 0xff, 0xff,  // mov rsi, [rbp-0D8h]
        0xe8, 0x3f, 0x78, 0x24, 0x00},  // call CFDictionaryContainsKey
       13,
       7,
       0x3c,
       0,
       {0}},
      {24,                                   // B at 0x7FF90E45259A
       {0xe8, 0xd3, 0x30, 0x24, 0x00,        // call CFStringCompare (FaceZoom)
        0x48, 0x85, 0xc0,                    // test rax, rax
        0x74, 0x7f,                          // jz FaceZoom
        0x80, 0x7b, 0x50, 0x00,              // cmp byte [rbx+50h], 0
        0x0f, 0x84, 0xc6, 0x00, 0x00, 0x00,  // jz codec checks
        0x48, 0x8b, 0x7b, 0x10},             // mov rdi, [rbx+10h] (forwarding)
       10,
       10,
       0x120,
       kCcTgtLen,                                  // target 0x7FF90E4526BA
       {0x48, 0x8b, 0x05, 0x87, 0x87, 0x00, 0x33,  // mov rax, Usage@GOT
        0x48, 0x8b, 0x30,                          // mov rsi, [rax]
        0x45, 0x31, 0xe4,                          // xor r12d, r12d
        0x4c, 0x89, 0xff,                          // mov rdi, r15 (the key)
        0x31, 0xd2,                                // xor edx, edx
        0xe8, 0xa1, 0x2f, 0x24, 0x00,              // call CFStringCompare
        0x48, 0x85, 0xc0,                          // test rax, rax
        0x0f, 0x85, 0xd4, 0xfe, 0xff, 0xff}},      // jnz forwarding path
      {160,                                        // E at 0x7FF90E43CBED
       {0x55,                                      // +0x00 push rbp
        0x48, 0x89, 0xe5,                          // +0x01 mov rbp, rsp
        0x53,                                      // +0x04 push rbx
        0x50,                                      // +0x05 push rax
        0xe8, 0x4c, 0xff, 0xff, 0xff,  // +0x06 call the board-id read
        0x48, 0x85, 0xc0,              // +0x0b test rax, rax
        0x74, 0x37,                    // +0x0e jz +0x47
        0x48, 0x89, 0xc3,              // +0x10 mov rbx, rax
        0x48, 0x8d, 0x35, 0x99, 0x21, 0x02,
        0x33,                          // +0x13 lea rsi, Mac-7BA5B2D9E42DDD94
        0x48, 0x89, 0xc7,              // +0x1a mov rdi, rax
        0x31, 0xd2,                    // +0x1d xor edx, edx
        0xe8, 0x61, 0x8a, 0x25, 0x00,  // +0x1f call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x24 test rax, rax
        0x74, 0x4d,                    // +0x27 jz +0x76
        0x48, 0x8d, 0x35, 0xa3, 0x21, 0x02,
        0x33,                          // +0x29 lea rsi, Mac-27AD2F918AE68F61
        0x48, 0x89, 0xdf,              // +0x30 mov rdi, rbx
        0x31, 0xd2,                    // +0x33 xor edx, edx
        0xe8, 0x4b, 0x8a, 0x25, 0x00,  // +0x35 call CFStringCompare
        0x48, 0x85, 0xc0,              // +0x3a test rax, rax
        0x74, 0x37,                    // +0x3d jz +0x76
        0x48, 0x89, 0xdf,              // +0x3f mov rdi, rbx
        0xe8, 0x0e, 0x8a, 0x25, 0x00,  // +0x42 call CFRelease
        0x48, 0x8d, 0x3d, 0x85, 0x29, 0x02,
        0x33,  // +0x47 lea rdi, BridgeEncode
        0x48, 0x8d, 0x35, 0x5e, 0x20, 0x02,
        0x33,        // +0x4e lea rsi, com.apple.VideoProcessing
        0x31, 0xdb,  // +0x55 xor ebx, ebx
        0x31, 0xd2,  // +0x57 xor edx, edx
        0xe8, 0xe5, 0x89, 0x25, 0x00,  // +0x59 call
                                       // CFPreferencesGetAppBooleanValue
        0x84, 0xc0,                    // +0x5e test al, al
        0x74, 0x1e,                    // +0x60 jz +0x80
        0xbf, 0x03, 0x00, 0x00, 0x00,  // +0x62 mov edi, 3
        0xe8, 0xed, 0x91, 0x25, 0x00,  // +0x67 call
                                       // remote_device_copy_unique_of_type
        0x48, 0x85, 0xc0,              // +0x6c test rax, rax
        0x74, 0x18,                    // +0x6f jz +0x89
        0x48, 0x89, 0xc7,              // +0x71 mov rdi, rax
        0xeb, 0x03,                    // +0x74 jmp +0x79
        0x48, 0x89, 0xdf,              // +0x76 mov rdi, rbx
        0xe8, 0xd7, 0x89, 0x25, 0x00,  // +0x79 call CFRelease
        0xb3, 0x01,                    // +0x7e mov bl, 1
        0x89, 0xd8,                    // +0x80 mov eax, ebx
        0x48, 0x83, 0xc4, 0x08,        // +0x82 add rsp, 8
        0x5b,                          // +0x86 pop rbx
        0x5d,                          // +0x87 pop rbp
        0xc3,                          // +0x88 retn
        0x48, 0x8d, 0x35, 0x63, 0x29, 0x02,
        0x33,        // +0x89 lea rsi, Remote encode ... ignoring
        0x31, 0xdb,  // +0x90 xor ebx, ebx
        0xbf, 0x04, 0x00, 0x00, 0x00,  // +0x92 mov edi, 4
        0x31, 0xc0,                    // +0x97 xor eax, eax
        0xe8, 0x81, 0x89, 0x25, 0x00,  // +0x99 call CFLog
        0xeb, 0xe0},                   // +0x9e jmp +0x80
       kCcEFirst,
       2,
       kCcERelease,
       0,
       {0}}}},
};
// clang-format on
const CcBuild* cc_build(const char* uuid) {
  for (size_t i = 0; i < sizeof(kCcBuilds) / sizeof(kCcBuilds[0]); i++)
    if (!strcmp(kCcBuilds[i].uuid, uuid)) return &kCcBuilds[i];
  return NULL;
}
const CcBuild* cc_build_at(size_t i) {
  return i < sizeof(kCcBuilds) / sizeof(kCcBuilds[0]) ? &kCcBuilds[i] : NULL;
}

static int32_t get32(const uint8_t* p) {
  int32_t v;
  memcpy(&v, p, 4);
  return v;
}

void build_cc(const CcSite* s, uint8_t out[kCcMaxWrite]) {
  static const uint8_t nop5[5] = {0x0f, 0x1f, 0x44, 0x00, 0x00};
  if (s->n == 7) {  // A: jmp short to the removal, then a nop
    out[0] = 0xeb;
    out[1] = (uint8_t)(int8_t)((int)s->tgtDist - (s->off + 2));
    memcpy(out + 2, nop5, 5);
  } else if (s->n == 10) {  // B: jmp to the DecoderUsage check, then a nop
    out[0] = 0xe9;
    put32(out + 1, (int64_t)s->tgtDist - (s->off + 5));
    memcpy(out + 5, nop5, 5);
  } else if (s->n == 2) {  // E: jmp short past the board-id compares
    out[0] = 0xeb;
    out[1] = (uint8_t)(int8_t)((int)s->tgtDist - (s->off + 2));
  }
}

// Offset of `mov rsi, [rbp+disp32]` (48 8B B5) within the first 10 bytes
// after `at`, -1 if none: the key's stack slot read by the removal.
static int slot_load(const uint8_t* p, int len, int at) {
  for (int i = at; i < at + 10 && i + 7 <= len; i++)
    if (p[i] == 0x48 && p[i + 1] == 0x8b && p[i + 2] == 0xb5) return i;
  return -1;
}

// The structural checks each site must pass on top of its exact bytes.
static const char* cc_shape(int k, const CcSite* s) {
  if (s->len > kCcMaxFind || s->off + s->n > s->len) return "bad table entry";
  if (k == 0)
    return s->n == 0 && s->len >= 17 && s->find[0] == 0x48 &&
                   s->find[1] == 0x8b && s->find[2] == 0x05 &&
                   s->find[10] == 0x48 && s->find[11] == 0x89 &&
                   s->find[12] == 0x85
               ? NULL
               : "site K is not a key load and store";
  if (k == 3) {
    // push rbp; mov rbp, rsp; push rbx; push rax; call (the board-id read),
    // then twice "lea rsi, <board-id>; mov rdi, rax|rbx; xor edx, edx; call;
    // test rax, rax; jz <match>" with the same call and the same match, then
    // "mov rdi, rbx; call (CFRelease); lea rdi, <BridgeEncode>"
    static const uint8_t head[] = {0x55, 0x48, 0x89, 0xe5, 0x53, 0x50, 0xe8};
    const uint8_t* f = s->find;
    const int a = kCcEFirst, b = kCcESecond, r = kCcERelease;
    if (s->n != 2 || s->tgtLen || s->off != a || s->tgtDist != r ||
        s->len < r + 15 || memcmp(f, head, sizeof(head)) != 0 || f[a] != 0x48 ||
        f[a + 1] != 0x8d || f[a + 2] != 0x35 || f[a + 7] != 0x48 ||
        f[a + 8] != 0x89 || f[a + 9] != 0xc7 || f[a + 10] != 0x31 ||
        f[a + 12] != 0xe8 || f[a + 20] != 0x74 || f[b] != 0x48 ||
        f[b + 1] != 0x8d || f[b + 2] != 0x35 || f[b + 7] != 0x48 ||
        f[b + 8] != 0x89 || f[b + 9] != 0xdf || f[b + 10] != 0x31 ||
        f[b + 12] != 0xe8 || f[b + 20] != 0x74 || a + 22 != b || b + 22 != r ||
        f[r] != 0x48 || f[r + 1] != 0x89 || f[r + 2] != 0xdf ||
        f[r + 3] != 0xe8 || f[r + 8] != 0x48 || f[r + 9] != 0x8d ||
        f[r + 10] != 0x3d)
      return "site E is not the board-id check";
    // both compares call the same function and jump to the same match
    if (a + 17 + get32(f + a + 13) != b + 17 + get32(f + b + 13) ||
        a + 22 + (int8_t)f[a + 21] != b + 22 + (int8_t)f[b + 21])
      return "site E: the two board-id compares differ";
    return NULL;
  }
  if (k == 1) {
    int8_t rel = (int8_t)((int)s->tgtDist - (s->off + 2));
    if (s->n != 7 || s->tgtLen || s->find[s->off] != 0x3d ||
        s->find[s->off + 5] != 0x7f || s->tgtDist + 15 > s->len ||
        s->off + 2 + rel != s->tgtDist || s->find[s->len - 5] != 0xe8 ||
        slot_load(s->find, s->len, s->tgtDist) < 0)
      return "site A is not a codec check and the Usage removal";
    return NULL;
  }
  if (s->n != 10 || s->tgtLen != kCcTgtLen || s->find[s->off] != 0x80 ||
      s->find[s->off + 4] != 0x0f || s->find[s->off + 5] != 0x84 ||
      s->tgt[0] != 0x48 || s->tgt[1] != 0x8b || s->tgt[2] != 0x05 ||
      s->tgt[kCcTgtLen - 6] != 0x0f || s->tgt[kCcTgtLen - 5] != 0x85)
    return "site B is not a flag test and the Usage check";
  // the check's "not DecoderUsage" jump must land where the original went for
  // a session with the flag set (right after the replaced bytes)
  int64_t notUsage =
      (int64_t)s->tgtDist + kCcTgtLen + get32(s->tgt + kCcTgtLen - 4);
  if (notUsage != s->off + s->n)
    return "site B: the Usage check does not rejoin the original path";
  return NULL;
}

const CcBuild* cc_locate(const CcBuild* b, const uint8_t* text, size_t size,
                         uint64_t textVm, uint64_t sites[kCcSites], char* why,
                         size_t whyLen) {
  for (int k = 0; k < kCcSites; k++) {
    const CcSite* s = &b->site[k];
    const char* bad = cc_shape(k, s);
    if (bad) {
      snprintf(why, whyLen, "%s", bad);
      return NULL;
    }
    size_t at = 0, m = 0;
    for (size_t i = 0; i + s->len <= size; i++)
      if (text[i] == s->find[0] && !memcmp(text + i, s->find, s->len)) {
        m++;
        at = i;
      }
    if (m != 1) {
      snprintf(why, whyLen, "site %c found %zu times, expected once",
               kCcSiteName[k], m);
      return NULL;
    }
    if (s->tgtLen && (at + s->tgtDist + s->tgtLen > size ||
                      memcmp(text + at + s->tgtDist, s->tgt, s->tgtLen) != 0)) {
      snprintf(why, whyLen, "site B: the Usage check is not at its place");
      return NULL;
    }
    sites[k] = textVm + at;
  }
  // K and B load the same key; A's removal reads the slot K stores it in
  const CcSite *K = &b->site[0], *A = &b->site[1], *B = &b->site[2];
  uint64_t gotK = sites[0] + 7 + (int64_t)get32(K->find + 3);
  uint64_t gotB = sites[2] + B->tgtDist + 7 + (int64_t)get32(B->tgt + 3);
  if (gotK != gotB) {
    snprintf(why, whyLen, "sites K and B do not load the same key");
    return NULL;
  }
  if (get32(K->find + 13) !=
      get32(A->find + slot_load(A->find, A->len, A->tgtDist) + 3)) {
    snprintf(why, whyLen, "site A does not remove the key K stores");
    return NULL;
  }
  // E's board-id compares call the CFStringCompare that B's check calls
  const CcSite* E = &b->site[3];
  uint64_t cmpB = sites[2] + B->tgtDist + 23 + (int64_t)get32(B->tgt + 19);
  uint64_t cmpE =
      sites[3] + kCcEFirst + 17 + (int64_t)get32(E->find + kCcEFirst + 13);
  if (cmpB != cmpE) {
    snprintf(why, whyLen, "site E does not call B's CFStringCompare");
    return NULL;
  }
  return b;
}

int cc_site_state(const CcSite* s, const uint8_t* cur, const uint8_t* curTgt) {
  if (s->tgtLen && memcmp(curTgt, s->tgt, s->tgtLen) != 0) return -1;
  if (memcmp(cur, s->find, s->off) != 0 ||
      memcmp(cur + s->off + s->n, s->find + s->off + s->n,
             s->len - s->off - s->n) != 0)
    return -1;
  if (!memcmp(cur + s->off, s->find + s->off, s->n)) return 0;
  uint8_t w[kCcMaxWrite];
  build_cc(s, w);
  return memcmp(cur + s->off, w, s->n) ? -1 : 1;
}

// Validated builds of AMDRadeonVADriver2 for the 10-bit HEVC VCN 3 fixes.
static const Hevc10Build kHevc10Builds[] = {
    {"26.7.4 (25G429), 26.7.5 (25G450)",
     "888CDD0A-D948-3FA0-94F4-46D6B4CB01CA",
     // 26.7.4 final: same driver code as 25G422 and 26.7.3 (all 2760 functions
     // identical); the sites sit at the same offsets in __text
     // Site A: Vcn3Encoder::setInputAndOutputFormatParams +0x2a (96 bytes)
     {0x74, 0x29, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x23, 0xc5, 0xfb, 0x10, 0x05, 0x4e, 0x92, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0x34, 0x92, 0x04, 0x00, 0xb0, 0x01,
      0xb9, 0x01, 0x00, 0x00, 0x00, 0xeb, 0x0c, 0xc5, 0xfa, 0x10, 0x05, 0xcb,
      0x98, 0x03, 0x00, 0x31, 0xc9, 0x31, 0xc0, 0x89, 0x4d, 0xc4, 0x89, 0x4d,
      0xcc, 0xc5, 0xf8, 0x13, 0x45, 0xd4, 0x80, 0xbb, 0x2c, 0x05, 0x00, 0x00,
      0x01, 0x75, 0x0a, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00, 0x00, 0x89, 0x4d,
      0xec, 0x84, 0xc0, 0x74, 0x07, 0xc7, 0x45, 0xe8, 0x01, 0x00, 0x00, 0x00},
     {0x74, 0x35, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x27, 0xc5, 0xfb, 0x10, 0x05, 0x4e, 0x92, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0x34, 0x92, 0x04, 0x00, 0xb8, 0x01,
      0x00, 0x00, 0x00, 0x89, 0x45, 0xc4, 0x89, 0x45, 0xcc, 0x89, 0x45, 0xe8,
      0xc5, 0xf8, 0x13, 0x45, 0xd4, 0xeb, 0x02, 0x31, 0xc0, 0x80, 0xbb, 0x2c,
      0x05, 0x00, 0x00, 0x01, 0x75, 0x14, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00,
      0x00, 0x89, 0x4d, 0xec, 0x84, 0xc0, 0x75, 0x06, 0x89, 0x4d, 0xd4, 0x89,
      0x4d, 0xd8, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90},
     // Site B: AVDVcn3HevcEncDataProcessor::setupDeblocking +0x83 (find 52,
     // write 45)
     {0x48, 0x8b, 0x49, 0x28, 0x48, 0x89, 0x4d, 0xd0, 0x49, 0x8b, 0x4e,
      0x20, 0x48, 0x8b, 0x91, 0x50, 0x03, 0x00, 0x00, 0x31, 0xc9, 0x80,
      0xba, 0x9d, 0x02, 0x00, 0x00, 0x00, 0x75, 0x0c, 0x31, 0xc9, 0x80,
      0xba, 0x9e, 0x02, 0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d,
      0xd8, 0x80, 0x3d, 0xfa, 0x94, 0xe5, 0x32, 0x01},
     {0x49, 0x8b, 0x97, 0x50, 0x03, 0x00, 0x00, 0xc5, 0xfa, 0x7e, 0x41, 0x28,
      0xc5, 0xfa, 0x7e, 0x8a, 0x84, 0x07, 0x00, 0x00, 0xc5, 0xf9, 0xfe, 0xc1,
      0xc5, 0xf9, 0xd6, 0x45, 0xd0, 0x31, 0xc9, 0x66, 0x83, 0xba, 0x9d, 0x02,
      0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d, 0xd8}},
    {"26.7.4 (25G422)",
     "F7D8F584-9EC1-39DB-857C-769697294957",
     // 26.7.4: same driver code as 26.7.3 (all 2760 functions identical; only a
     // build path in __cstring differs)
     // Site A: Vcn3Encoder::setInputAndOutputFormatParams +0x2a (96 bytes)
     {0x74, 0x29, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x23, 0xc5, 0xfb, 0x10, 0x05, 0x4e, 0x92, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0x34, 0x92, 0x04, 0x00, 0xb0, 0x01,
      0xb9, 0x01, 0x00, 0x00, 0x00, 0xeb, 0x0c, 0xc5, 0xfa, 0x10, 0x05, 0xcb,
      0x98, 0x03, 0x00, 0x31, 0xc9, 0x31, 0xc0, 0x89, 0x4d, 0xc4, 0x89, 0x4d,
      0xcc, 0xc5, 0xf8, 0x13, 0x45, 0xd4, 0x80, 0xbb, 0x2c, 0x05, 0x00, 0x00,
      0x01, 0x75, 0x0a, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00, 0x00, 0x89, 0x4d,
      0xec, 0x84, 0xc0, 0x74, 0x07, 0xc7, 0x45, 0xe8, 0x01, 0x00, 0x00, 0x00},
     {0x74, 0x35, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x27, 0xc5, 0xfb, 0x10, 0x05, 0x4e, 0x92, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0x34, 0x92, 0x04, 0x00, 0xb8, 0x01,
      0x00, 0x00, 0x00, 0x89, 0x45, 0xc4, 0x89, 0x45, 0xcc, 0x89, 0x45, 0xe8,
      0xc5, 0xf8, 0x13, 0x45, 0xd4, 0xeb, 0x02, 0x31, 0xc0, 0x80, 0xbb, 0x2c,
      0x05, 0x00, 0x00, 0x01, 0x75, 0x14, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00,
      0x00, 0x89, 0x4d, 0xec, 0x84, 0xc0, 0x75, 0x06, 0x89, 0x4d, 0xd4, 0x89,
      0x4d, 0xd8, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90},
     // Site B: AVDVcn3HevcEncDataProcessor::setupDeblocking +0x83 (find 52,
     // write 45)
     {0x48, 0x8b, 0x49, 0x28, 0x48, 0x89, 0x4d, 0xd0, 0x49, 0x8b, 0x4e,
      0x20, 0x48, 0x8b, 0x91, 0x50, 0x03, 0x00, 0x00, 0x31, 0xc9, 0x80,
      0xba, 0x9d, 0x02, 0x00, 0x00, 0x00, 0x75, 0x0c, 0x31, 0xc9, 0x80,
      0xba, 0x9e, 0x02, 0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d,
      0xd8, 0x80, 0x3d, 0xfa, 0x94, 0xe5, 0x32, 0x01},
     {0x49, 0x8b, 0x97, 0x50, 0x03, 0x00, 0x00, 0xc5, 0xfa, 0x7e, 0x41, 0x28,
      0xc5, 0xfa, 0x7e, 0x8a, 0x84, 0x07, 0x00, 0x00, 0xc5, 0xf9, 0xfe, 0xc1,
      0xc5, 0xf9, 0xd6, 0x45, 0xd0, 0x31, 0xc9, 0x66, 0x83, 0xba, 0x9d, 0x02,
      0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d, 0xd8}},
    {"26.7.3 (25G342)",
     "1181E2CA-31B3-3DF0-90E2-3AE70552D753",
     // Site A: Vcn3Encoder::setInputAndOutputFormatParams +0x2a (96 bytes)
     {0x74, 0x29, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x23, 0xc5, 0xfb, 0x10, 0x05, 0x4e, 0x92, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0x34, 0x92, 0x04, 0x00, 0xb0, 0x01,
      0xb9, 0x01, 0x00, 0x00, 0x00, 0xeb, 0x0c, 0xc5, 0xfa, 0x10, 0x05, 0xcb,
      0x98, 0x03, 0x00, 0x31, 0xc9, 0x31, 0xc0, 0x89, 0x4d, 0xc4, 0x89, 0x4d,
      0xcc, 0xc5, 0xf8, 0x13, 0x45, 0xd4, 0x80, 0xbb, 0x2c, 0x05, 0x00, 0x00,
      0x01, 0x75, 0x0a, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00, 0x00, 0x89, 0x4d,
      0xec, 0x84, 0xc0, 0x74, 0x07, 0xc7, 0x45, 0xe8, 0x01, 0x00, 0x00, 0x00},
     {0x74, 0x35, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x27, 0xc5, 0xfb, 0x10, 0x05, 0x4e, 0x92, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0x34, 0x92, 0x04, 0x00, 0xb8, 0x01,
      0x00, 0x00, 0x00, 0x89, 0x45, 0xc4, 0x89, 0x45, 0xcc, 0x89, 0x45, 0xe8,
      0xc5, 0xf8, 0x13, 0x45, 0xd4, 0xeb, 0x02, 0x31, 0xc0, 0x80, 0xbb, 0x2c,
      0x05, 0x00, 0x00, 0x01, 0x75, 0x14, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00,
      0x00, 0x89, 0x4d, 0xec, 0x84, 0xc0, 0x75, 0x06, 0x89, 0x4d, 0xd4, 0x89,
      0x4d, 0xd8, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90},
     // Site B: AVDVcn3HevcEncDataProcessor::setupDeblocking +0x83 (find 52,
     // write 45)
     {0x48, 0x8b, 0x49, 0x28, 0x48, 0x89, 0x4d, 0xd0, 0x49, 0x8b, 0x4e,
      0x20, 0x48, 0x8b, 0x91, 0x50, 0x03, 0x00, 0x00, 0x31, 0xc9, 0x80,
      0xba, 0x9d, 0x02, 0x00, 0x00, 0x00, 0x75, 0x0c, 0x31, 0xc9, 0x80,
      0xba, 0x9e, 0x02, 0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d,
      0xd8, 0x80, 0x3d, 0xfa, 0x94, 0xe5, 0x32, 0x01},
     {0x49, 0x8b, 0x97, 0x50, 0x03, 0x00, 0x00, 0xc5, 0xfa, 0x7e, 0x41, 0x28,
      0xc5, 0xfa, 0x7e, 0x8a, 0x84, 0x07, 0x00, 0x00, 0xc5, 0xf9, 0xfe, 0xc1,
      0xc5, 0xf9, 0xd6, 0x45, 0xd0, 0x31, 0xc9, 0x66, 0x83, 0xba, 0x9d, 0x02,
      0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d, 0xd8}},
    {"15.8.4 (24H326), 15.8.5 (24H350)",
     "942B1F75-A90A-3C92-A5B6-FA125FBB6AB4",
     // same driver code as 15.8.3, at the same address: the same bytes
     {0x74, 0x29, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x23, 0xc5, 0xfb, 0x10, 0x05, 0xee, 0xcd, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0xd4, 0xcd, 0x04, 0x00, 0xb0, 0x01,
      0xb9, 0x01, 0x00, 0x00, 0x00, 0xeb, 0x0c, 0xc5, 0xfa, 0x10, 0x05, 0x3b,
      0xd4, 0x03, 0x00, 0x31, 0xc9, 0x31, 0xc0, 0x89, 0x4d, 0xc4, 0x89, 0x4d,
      0xcc, 0xc5, 0xf8, 0x13, 0x45, 0xd4, 0x80, 0xbb, 0x2c, 0x05, 0x00, 0x00,
      0x01, 0x75, 0x0a, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00, 0x00, 0x89, 0x4d,
      0xec, 0x84, 0xc0, 0x74, 0x07, 0xc7, 0x45, 0xe8, 0x01, 0x00, 0x00, 0x00},
     {0x74, 0x35, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x27, 0xc5, 0xfb, 0x10, 0x05, 0xee, 0xcd, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0xd4, 0xcd, 0x04, 0x00, 0xb8, 0x01,
      0x00, 0x00, 0x00, 0x89, 0x45, 0xc4, 0x89, 0x45, 0xcc, 0x89, 0x45, 0xe8,
      0xc5, 0xf8, 0x13, 0x45, 0xd4, 0xeb, 0x02, 0x31, 0xc0, 0x80, 0xbb, 0x2c,
      0x05, 0x00, 0x00, 0x01, 0x75, 0x14, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00,
      0x00, 0x89, 0x4d, 0xec, 0x84, 0xc0, 0x75, 0x06, 0x89, 0x4d, 0xd4, 0x89,
      0x4d, 0xd8, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90},
     // Site B
     {0x48, 0x8b, 0x49, 0x28, 0x48, 0x89, 0x4d, 0xd0, 0x49, 0x8b, 0x4e,
      0x20, 0x48, 0x8b, 0x91, 0x50, 0x03, 0x00, 0x00, 0x31, 0xc9, 0x80,
      0xba, 0x9d, 0x02, 0x00, 0x00, 0x00, 0x75, 0x0c, 0x31, 0xc9, 0x80,
      0xba, 0x9e, 0x02, 0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d,
      0xd8, 0x80, 0x3d, 0xf2, 0x7b, 0xe2, 0x3a, 0x01},
     {0x49, 0x8b, 0x97, 0x50, 0x03, 0x00, 0x00, 0xc5, 0xfa, 0x7e, 0x41, 0x28,
      0xc5, 0xfa, 0x7e, 0x8a, 0x84, 0x07, 0x00, 0x00, 0xc5, 0xf9, 0xfe, 0xc1,
      0xc5, 0xf9, 0xd6, 0x45, 0xd0, 0x31, 0xc9, 0x66, 0x83, 0xba, 0x9d, 0x02,
      0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d, 0xd8}},
    {"15.8.2 (24H232) and 15.8.3 (24H241)",
     "5D90FED3-BCBF-3475-9F4B-8FC00026D3AB",
     // 15.8.2 and 15.8.3 share this driver (and its place in both dyld
     // caches). Both functions match 26.7.3 apart from rip-relative
     // displacements, and AvdVcn3HevcHeaderEncode::encodeSliceHeader reads
     // the slice QP offsets at the same 0x784.
     // Site A: Vcn3Encoder::setInputAndOutputFormatParams +0x2a (96 bytes);
     // the replacement keeps this build's two vmovsd displacements
     {0x74, 0x29, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x23, 0xc5, 0xfb, 0x10, 0x05, 0xee, 0xcd, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0xd4, 0xcd, 0x04, 0x00, 0xb0, 0x01,
      0xb9, 0x01, 0x00, 0x00, 0x00, 0xeb, 0x0c, 0xc5, 0xfa, 0x10, 0x05, 0x3b,
      0xd4, 0x03, 0x00, 0x31, 0xc9, 0x31, 0xc0, 0x89, 0x4d, 0xc4, 0x89, 0x4d,
      0xcc, 0xc5, 0xf8, 0x13, 0x45, 0xd4, 0x80, 0xbb, 0x2c, 0x05, 0x00, 0x00,
      0x01, 0x75, 0x0a, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00, 0x00, 0x89, 0x4d,
      0xec, 0x84, 0xc0, 0x74, 0x07, 0xc7, 0x45, 0xe8, 0x01, 0x00, 0x00, 0x00},
     {0x74, 0x35, 0x3d, 0x72, 0x30, 0x31, 0x6c, 0x74, 0x11, 0x3d, 0x62, 0x67,
      0x72, 0x61, 0x75, 0x27, 0xc5, 0xfb, 0x10, 0x05, 0xee, 0xcd, 0x04, 0x00,
      0xeb, 0x08, 0xc5, 0xfb, 0x10, 0x05, 0xd4, 0xcd, 0x04, 0x00, 0xb8, 0x01,
      0x00, 0x00, 0x00, 0x89, 0x45, 0xc4, 0x89, 0x45, 0xcc, 0x89, 0x45, 0xe8,
      0xc5, 0xf8, 0x13, 0x45, 0xd4, 0xeb, 0x02, 0x31, 0xc0, 0x80, 0xbb, 0x2c,
      0x05, 0x00, 0x00, 0x01, 0x75, 0x14, 0x0f, 0xb6, 0x8b, 0x2c, 0x04, 0x00,
      0x00, 0x89, 0x4d, 0xec, 0x84, 0xc0, 0x75, 0x06, 0x89, 0x4d, 0xd4, 0x89,
      0x4d, 0xd8, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90},
     // Site B: AVDVcn3HevcEncDataProcessor::setupDeblocking +0x83 (find 52,
     // write 45); the replacement has no rip-relative operand
     {0x48, 0x8b, 0x49, 0x28, 0x48, 0x89, 0x4d, 0xd0, 0x49, 0x8b, 0x4e,
      0x20, 0x48, 0x8b, 0x91, 0x50, 0x03, 0x00, 0x00, 0x31, 0xc9, 0x80,
      0xba, 0x9d, 0x02, 0x00, 0x00, 0x00, 0x75, 0x0c, 0x31, 0xc9, 0x80,
      0xba, 0x9e, 0x02, 0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d,
      0xd8, 0x80, 0x3d, 0xf2, 0x7b, 0xe2, 0x3a, 0x01},
     {0x49, 0x8b, 0x97, 0x50, 0x03, 0x00, 0x00, 0xc5, 0xfa, 0x7e, 0x41, 0x28,
      0xc5, 0xfa, 0x7e, 0x8a, 0x84, 0x07, 0x00, 0x00, 0xc5, 0xf9, 0xfe, 0xc1,
      0xc5, 0xf9, 0xd6, 0x45, 0xd0, 0x31, 0xc9, 0x66, 0x83, 0xba, 0x9d, 0x02,
      0x00, 0x00, 0x00, 0x0f, 0x94, 0xc1, 0x89, 0x4d, 0xd8}},
};
const Hevc10Build* hevc10_build(const char* uuid) {
  for (size_t i = 0; i < sizeof(kHevc10Builds) / sizeof(kHevc10Builds[0]); i++)
    if (!strcmp(kHevc10Builds[i].uuid, uuid)) return &kHevc10Builds[i];
  return NULL;
}

// ---- widedec ----

// Same bytes in every build of the table.
#define WIDEDEC_DPB                                                       \
  {0x83, 0xc0, 0x3f,             /* add eax, 3Fh */                       \
   0x25, 0xc0, 0xff, 0xff, 0x03, /* and eax, 3FFFFC0h: width */           \
   0x83, 0xc2, 0x3f,             /* add edx, 3Fh */                       \
   0x83, 0xe2, 0xc0,             /* and edx, 0FFFFFFC0h: height */        \
   0x0f, 0xaf, 0xc1,             /* imul eax, ecx: pictures plus one */   \
   0x0f, 0xaf, 0xc2,             /* imul eax, edx */                      \
   0x8d, 0x04, 0xc0,             /* lea eax, [rax+rax*8] */               \
   0xc1, 0xe8, 0x02,             /* shr eax, 2 */                         \
   0xeb, 0x19}                   /* jmp to the return */
static const WidedecBuild kWidedecBuilds[] = {
    {"26.7.4 (25G429), 26.7.5 (25G450)",
     "888CDD0A-D948-3FA0-94F4-46D6B4CB01CA",  // sites 0x5D4BF, 0x41DEB
     {0x80, 0xbb, 0x78, 0xb3, 0x00, 0x00, 0x01,   // cmp byte [rbx+0B378h], 1
      0x0f, 0x85, 0x19, 0x01, 0x00, 0x00,         // jne to the 4096 check
      0x44, 0x3b, 0x9b, 0x24, 0xb3, 0x00, 0x00},  // cmp r11d, [rbx+0B324h]
     WIDEDEC_DPB},
    {"26.7.4 (25G422)",
     "F7D8F584-9EC1-39DB-857C-769697294957",  // sites 0x5D4BF, 0x41DEB
     {0x80, 0xbb, 0x78, 0xb3, 0x00, 0x00, 0x01,
      0x0f, 0x85, 0x19, 0x01, 0x00, 0x00,
      0x44, 0x3b, 0x9b, 0x24, 0xb3, 0x00, 0x00},
     WIDEDEC_DPB},
    {"26.7.3 (25G342)",
     "1181E2CA-31B3-3DF0-90E2-3AE70552D753",  // sites 0x5D4BF, 0x41DEB
     {0x80, 0xbb, 0x78, 0xb3, 0x00, 0x00, 0x01,
      0x0f, 0x85, 0x19, 0x01, 0x00, 0x00,
      0x44, 0x3b, 0x9b, 0x24, 0xb3, 0x00, 0x00},
     WIDEDEC_DPB},
    {"15.8.4 (24H326), 15.8.5 (24H350)",
     "942B1F75-A90A-3C92-A5B6-FA125FBB6AB4",  // sites 0x5B459, 0x3E6C3
     {0x80, 0xbb, 0x78, 0xb3, 0x00, 0x00, 0x01,
      0x0f, 0x85, 0x18, 0x01, 0x00, 0x00,
      0x44, 0x3b, 0x9b, 0x24, 0xb3, 0x00, 0x00},
     WIDEDEC_DPB},
    {"15.8.2 (24H232), 15.8.3 (24H241)",
     "5D90FED3-BCBF-3475-9F4B-8FC00026D3AB",  // sites 0x5B459, 0x3E6C3
     {0x80, 0xbb, 0x78, 0xb3, 0x00, 0x00, 0x01,
      0x0f, 0x85, 0x18, 0x01, 0x00, 0x00,
      0x44, 0x3b, 0x9b, 0x24, 0xb3, 0x00, 0x00},
     WIDEDEC_DPB},
};
const uint8_t kWidedecCapRepl[kWidedecCapLen] = {
    0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00};  // nop word [rax+rax]
const uint8_t kWidedecDpbRepl[kWidedecDpbLen] = {
    0x0f, 0xaf, 0xc2,   // imul eax, edx
    0x8d, 0x04, 0xc0,   // lea eax, [rax+rax*8]
    0xc1, 0xe8, 0x02,   // shr eax, 2
    0x0f, 0xaf, 0xc1};  // imul eax, ecx
const WidedecBuild* widedec_build(const char* uuid) {
  for (size_t i = 0; i < sizeof(kWidedecBuilds) / sizeof(kWidedecBuilds[0]);
       i++)
    if (!strcmp(kWidedecBuilds[i].uuid, uuid)) return &kWidedecBuilds[i];
  return NULL;
}
const WidedecBuild* widedec_build_at(size_t i) {
  return i < sizeof(kWidedecBuilds) / sizeof(kWidedecBuilds[0])
             ? &kWidedecBuilds[i]
             : NULL;
}
static int widedec_state_of(const uint8_t* cur, const uint8_t* find, size_t len,
                            const uint8_t* repl, size_t off, size_t n) {
  if (memcmp(cur, find, off) ||
      memcmp(cur + off + n, find + off + n, len - off - n))
    return -1;
  return !memcmp(cur + off, find + off, n) ? 0
         : !memcmp(cur + off, repl, n)     ? 1
                                           : -1;
}
int widedec_cap_state(const WidedecBuild* b,
                      const uint8_t cur[kWidedecCapFindLen]) {
  return widedec_state_of(cur, b->capFind, kWidedecCapFindLen, kWidedecCapRepl,
                          kWidedecCapOff, kWidedecCapLen);
}
int widedec_dpb_state(const WidedecBuild* b,
                      const uint8_t cur[kWidedecDpbFindLen]) {
  return widedec_state_of(cur, b->dpbFind, kWidedecDpbFindLen, kWidedecDpbRepl,
                          kWidedecDpbOff, kWidedecDpbLen);
}

// ---- async ----

#define ASYNC_ENTRY_R15 {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57}  // push rbp; mov rbp,rsp; push r15
#define ASYNC_ENTRY_R14 {0x55, 0x48, 0x89, 0xe5, 0x41, 0x56}  // ...; push r14
#define SITES_267                                                          \
  {{0xB280, 6, ASYNC_ENTRY_R15},                                                 \
   {0xB437, 6, {0x49, 0x83, 0xfe, 0x01, 0x75, 0x74}}, /* cmp r14,1; jne */ \
   {0xB4F7, 19, {0x48, 0x8b, 0xbb, 0x18, 0xbb, 0x0a, 0x00, /* rdi=group */ \
                 0x48, 0xc7, 0xc6, 0xff, 0xff, 0xff, 0xff, /* rsi=-1 */    \
                 0xe8, 0x46, 0xcf, 0x01, 0x00}}, /* dispatch_group_wait */  \
   {0xB5BE, 6, ASYNC_ENTRY_R15},                                                 \
   {0xBDD6, 6, ASYNC_ENTRY_R14},                                                 \
   {0xB2AA, 19, {0x48, 0x81, 0xc7, 0x90, 0xba, 0x0a, 0x00, /* rdi+=pts */  \
                 0x4c, 0x8d, 0x7e, 0x54,       /* lea r15, [rsi+0x54] */    \
                 0x4c, 0x89, 0xfe,             /* mov rsi, r15 */          \
                 0xe8, 0xc9, 0x2f, 0x00, 0x00}}} /* call the pts push */
#define PUSH_267                                                             \
  {0x48, 0x8b, 0xb5, 0xc8, 0xfe, 0xff, 0xff, 0x80, 0x7e, 0x50, 0x01, 0x75,   \
   0x2d, 0x48, 0x8b, 0x46, 0x30, 0x48, 0x3b, 0x83, 0x50, 0xba, 0x0a, 0x00,   \
   0x76, 0x19, 0x48, 0x83, 0xc6, 0x30, 0x48, 0x8d, 0xbb, 0x48, 0xbb, 0x0a,   \
   0x00, 0xe8, 0x4e, 0x3b, 0x00, 0x00, 0x48, 0x8b, 0xb5, 0xc8, 0xfe, 0xff,   \
   0xff, 0xeb, 0x07, 0x48, 0x89, 0x83, 0x50, 0xba, 0x0a, 0x00, 0x48, 0x81,   \
   0xc3, 0xe8, 0xba, 0x0a, 0x00, 0x48, 0x83, 0xc6, 0x28, 0x48, 0x89, 0xdf,   \
   0xe8, 0x39, 0x34, 0x00, 0x00}
#define DISP_267                                                             \
  {0x48, 0x8b, 0xbb, 0x18, 0xbb, 0x0a, 0x00, 0x48, 0x8b, 0xb3, 0x20, 0xbb,   \
   0x0a, 0x00, 0x48, 0x8b, 0x05, 0x8a, 0x7c, 0x02, 0x00, 0x48, 0x8d, 0x95,   \
   0x98, 0xfe, 0xff, 0xff, 0x48, 0x89, 0x02, 0x48, 0xc7, 0x42, 0x08, 0x00,   \
   0x00, 0x00, 0x40, 0x48, 0x8d, 0x05, 0xbc, 0x12, 0x00, 0x00, 0x48, 0x89,   \
   0x42, 0x10, 0x48, 0x8d, 0x05, 0xd6, 0x86, 0x02, 0x00, 0x48, 0x89, 0x42,   \
   0x18, 0x48, 0x89, 0x5a, 0x20, 0xe8, 0x4d, 0xcf, 0x01, 0x00}

// 15.8.2 and 15.8.3 share one plug-in, and the one of 15.8.4 and 15.8.5 has
// the same bytes in every section. Its EncodeFrame, the first bytes of
// CompleteFrames and the destructor, the record push and the worker dispatch
// are byte-identical to 26.7.3 apart from rel32 fields (code moved by 0x27C,
// the destructor by 0x26E); the object fields they use are the same, and
// every reference to those fields in the plug-in has a counterpart at the
// same place in the other build. The worker, the statistics block, the pts
// push and the emit match too up to their first return.
#define SITES_158                                                          \
  {{0xB4FC, 6, ASYNC_ENTRY_R15},                                                 \
   {0xB6B3, 6, {0x49, 0x83, 0xfe, 0x01, 0x75, 0x74}}, /* cmp r14,1; jne */ \
   {0xB773, 19, {0x48, 0x8b, 0xbb, 0x18, 0xbb, 0x0a, 0x00, /* rdi=group */ \
                 0x48, 0xc7, 0xc6, 0xff, 0xff, 0xff, 0xff, /* rsi=-1 */    \
                 0xe8, 0xb4, 0xd8, 0x01, 0x00}}, /* dispatch_group_wait */  \
   {0xB83A, 6, ASYNC_ENTRY_R15},                                                 \
   {0xC044, 6, ASYNC_ENTRY_R14},                                                 \
   {0xB526, 19, {0x48, 0x81, 0xc7, 0x90, 0xba, 0x0a, 0x00, /* rdi+=pts */  \
                 0x4c, 0x8d, 0x7e, 0x54,       /* lea r15, [rsi+0x54] */    \
                 0x4c, 0x89, 0xfe,             /* mov rsi, r15 */          \
                 0xe8, 0xc5, 0x2f, 0x00, 0x00}}} /* call the pts push */
#define PUSH_158                                                             \
  {0x48, 0x8b, 0xb5, 0xc8, 0xfe, 0xff, 0xff, 0x80, 0x7e, 0x50, 0x01, 0x75,   \
   0x2d, 0x48, 0x8b, 0x46, 0x30, 0x48, 0x3b, 0x83, 0x50, 0xba, 0x0a, 0x00,   \
   0x76, 0x19, 0x48, 0x83, 0xc6, 0x30, 0x48, 0x8d, 0xbb, 0x48, 0xbb, 0x0a,   \
   0x00, 0xe8, 0xbe, 0x3d, 0x00, 0x00, 0x48, 0x8b, 0xb5, 0xc8, 0xfe, 0xff,   \
   0xff, 0xeb, 0x07, 0x48, 0x89, 0x83, 0x50, 0xba, 0x0a, 0x00, 0x48, 0x81,   \
   0xc3, 0xe8, 0xba, 0x0a, 0x00, 0x48, 0x83, 0xc6, 0x28, 0x48, 0x89, 0xdf,   \
   0xe8, 0x69, 0x35, 0x00, 0x00}
#define DISP_158                                                             \
  {0x48, 0x8b, 0xbb, 0x18, 0xbb, 0x0a, 0x00, 0x48, 0x8b, 0xb3, 0x20, 0xbb,   \
   0x0a, 0x00, 0x48, 0x8b, 0x05, 0x0e, 0x7a, 0x02, 0x00, 0x48, 0x8d, 0x95,   \
   0x98, 0xfe, 0xff, 0xff, 0x48, 0x89, 0x02, 0x48, 0xc7, 0x42, 0x08, 0x00,   \
   0x00, 0x00, 0x40, 0x48, 0x8d, 0x05, 0xb4, 0x12, 0x00, 0x00, 0x48, 0x89,   \
   0x42, 0x10, 0x48, 0x8d, 0x05, 0x62, 0x84, 0x02, 0x00, 0x48, 0x89, 0x42,   \
   0x18, 0x48, 0x89, 0x5a, 0x20, 0xe8, 0xbb, 0xd8, 0x01, 0x00}

static const AsyncBuild kAsyncBuilds[] = {
    {"26.7.3 (25G342)", "D2B848E1-ACD9-396B-8948-0882C65F601F", SITES_267,
     0xB51C, PUSH_267, 0xB4B1, DISP_267, 0xB569},
    // __TEXT byte-identical to 26.7.3 (see the wide table)
    {"26.7.4 (25G429), 26.7.5 (25G450)", "E64B9957-1F58-3134-94D3-A16B74AB2C03",
     SITES_267, 0xB51C, PUSH_267, 0xB4B1, DISP_267, 0xB569},
    {"26.7.4 (25G422)", "01F6B94A-A77D-3549-B18B-CBA81F4630B3", SITES_267,
     0xB51C, PUSH_267, 0xB4B1, DISP_267, 0xB569},
    {"15.8.2 (24H232), 15.8.3 (24H241)", "FD24EB7C-0B0E-3438-A43B-133E93E94EFA",
     SITES_158, 0xB798, PUSH_158, 0xB72D, DISP_158, 0xB7E5},
    // every section byte-identical to 15.8.3 (see the wide table)
    {"15.8.4 (24H326), 15.8.5 (24H350)", "BD9B4E83-2270-3E43-8187-C83BB3C7E50C",
     SITES_158, 0xB798, PUSH_158, 0xB72D, DISP_158, 0xB7E5},
};

const AsyncBuild* async_build(const char* uuid) {
  for (size_t i = 0; i < sizeof(kAsyncBuilds) / sizeof(kAsyncBuilds[0]); i++)
    if (!strcmp(kAsyncBuilds[i].uuid, uuid)) return &kAsyncBuilds[i];
  return NULL;
}

static bool async_put_rel(uint8_t* at, uint64_t end, uint64_t to) {
  int64_t d = (int64_t)to - (int64_t)end;
  if (d != (int32_t)d) return false;
  int32_t x = (int32_t)d;
  memcpy(at, &x, 4);
  return true;
}

// rel32 of a 5-byte jmp/call written at `at`
static bool async_rel(uint8_t* p, uint64_t at, uint64_t to) {
  return async_put_rel(p + 1, at + 5, to);
}

// A copied instruction's rel32 (at copy offset pos, instruction ending at copy
// offset end) re-aimed at its original target.
static bool async_reloc(uint8_t* copy, uint64_t origVm, uint64_t newVm, size_t pos,
                  size_t end) {
  int32_t d;
  memcpy(&d, copy + pos, 4);
  return async_put_rel(copy + pos, newVm + end, origVm + end + (int64_t)d);
}

bool async_make(const AsyncBuild* b, uint64_t image, uint64_t cave,
                uint8_t outCave[kAsyncCaveLen],
                uint8_t outSite[kAsyncSites][kAsyncMaxSite]) {
  memset(outCave, 0xcc, kAsyncCaveLen);
  uint8_t* c = outCave;
  size_t n = 0;
  bool ok = true;
  const AsyncSite* w = &b->site[kAsyncWait];
  int32_t d;
  memcpy(&d, w->orig + 15, 4);
  const uint64_t waitStub = image + w->off + 19 + (int64_t)d;

  // wait(this in rdi): dispatch_group_wait(this->group, FOREVER) if the group
  // exists. Keeps the argument registers. Called from a function's first
  // instruction plus one call, so rsp is 16-aligned here and after 6 pushes.
  static const uint8_t waitHead[] = {
      0x57, 0x56, 0x52, 0x51, 0x41, 0x50, 0x41, 0x51,  // push rdi rsi rdx rcx r8 r9
      0x48, 0x8b, 0xbf, 0x18, 0xbb, 0x0a, 0x00,  // mov rdi, [rdi+0xABB18]
      0x48, 0x85, 0xff,                          // test rdi, rdi
      0x74, 0x0c,                                // jz +12
      0x48, 0xc7, 0xc6, 0xff, 0xff, 0xff, 0xff,  // mov rsi, -1
  };
  const size_t waitAt = n;
  memcpy(c + n, waitHead, sizeof(waitHead));
  n += sizeof(waitHead);
  c[n] = 0xe8;  // call dispatch_group_wait
  ok &= async_rel(c + n, cave + n, waitStub);
  n += 5;
  static const uint8_t waitTail[] = {0x41, 0x59, 0x41, 0x58, 0x59,
                                     0x5a, 0x5e, 0x5f, 0xc3};  // pops, ret
  memcpy(c + n, waitTail, sizeof(waitTail));
  n += sizeof(waitTail);

  // flag check on the object in rdi (EncodeFrame entry, pts site) or rbx (the
  // wait site): jne +skip when either flag is set
#define FLAGS(reg, skip)                                                 \
  do {                                                                   \
    static const uint8_t f[] = {0x80, reg, 0x28, 0xbb, 0x0a, 0x00, 0x00, \
                                0x75, (uint8_t)((skip) + 9),             \
                                0x83, reg, 0xd0, 0xba, 0x0a, 0x00, 0x00, \
                                0x75, (uint8_t)(skip)};                  \
    memcpy(c + n, f, sizeof(f));                                         \
    n += sizeof(f);                                                      \
  } while (0)
  enum { kRdi = 0xbf, kRbx = 0xbb };  // ModRM of [reg+disp32], /7

  // entries: call wait (EncodeFrame: plain path only), the 6 replaced bytes,
  // jmp back
  uint64_t to[kAsyncSites] = {0};
  static const int entries[] = {kAsyncEncEntry, kAsyncCompleteEntry,
                                kAsyncDtorEntry};
  for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); i++) {
    const AsyncSite* s = &b->site[entries[i]];
    to[entries[i]] = cave + n;
    if (entries[i] == kAsyncEncEntry) FLAGS(kRdi, 5);
    c[n] = 0xe8;
    ok &= async_rel(c + n, cave + n, cave + waitAt);
    n += 5;
    memcpy(c + n, s->orig, 6);
    n += 6;
    c[n] = 0xe9;
    ok &= async_rel(c + n, cave + n, image + s->off + 6);
    n += 5;
  }

  // the pts push: lea r15 always; the push itself on the plain path only
  const AsyncSite* pt = &b->site[kAsyncPts];
  memcpy(&d, pt->orig + 15, 4);
  const uint64_t ptsPush = image + pt->off + 19 + (int64_t)d;
  to[kAsyncPts] = cave + n;
  memcpy(c + n, pt->orig + 7, 4);  // lea r15, [rsi+0x54]
  n += 4;
  FLAGS(kRdi, 15);
  memcpy(c + n, pt->orig, 7);  // add rdi, 0xABA90
  n += 7;
  memcpy(c + n, pt->orig + 11, 3);  // mov rsi, r15
  n += 3;
  c[n] = 0xe8;
  ok &= async_rel(c + n, cave + n, ptsPush);
  n += 5;
  c[n] = 0xe9;  // skip: back after the site
  ok &= async_rel(c + n, cave + n, image + pt->off + 19);
  n += 5;

  // the wait site
  to[kAsyncWait] = cave + n;
  FLAGS(kRbx, 5);
  c[n] = 0xe9;  // plain path: jmp fastExit
  ok &= async_rel(c + n, cave + n, image + b->fastExit);
  n += 5;
  // stats path: the original wait (rel32 re-aimed)
  memcpy(c + n, w->orig, w->len);
  ok &= async_reloc(c + n, image + w->off, cave + n, 15, 19);
  n += w->len;
  // the pts push moved here: rdi = this + 0xABA90, rsi = r15 (a2 + 0x54, kept
  // in r15 since the entry)
  static const uint8_t ptsArgs[] = {0x48, 0x8d, 0xbb, 0x90, 0xba, 0x0a, 0x00,
                                    0x4c, 0x89, 0xfe};
  memcpy(c + n, ptsArgs, sizeof(ptsArgs));
  n += sizeof(ptsArgs);
  c[n] = 0xe8;
  ok &= async_rel(c + n, cave + n, ptsPush);
  n += 5;
  // the record push (two calls re-aimed); it leaves rbx = this + 0xABAE8
  memcpy(c + n, b->push, kAsyncPushLen);
  ok &= async_reloc(c + n, image + b->pushOff, cave + n, 0x26, 0x2a);
  ok &= async_reloc(c + n, image + b->pushOff, cave + n, 0x49, 0x4d);
  n += kAsyncPushLen;
  static const uint8_t back[] = {0x48, 0x81, 0xeb, 0xe8, 0xba, 0x0a,
                                 0x00};  // sub rbx, 0xABAE8
  memcpy(c + n, back, sizeof(back));
  n += sizeof(back);
  // the worker dispatch (GOT load, two leas and the call re-aimed)
  memcpy(c + n, b->disp, kAsyncDispLen);
  ok &= async_reloc(c + n, image + b->dispOff, cave + n, 0x11, 0x15);
  ok &= async_reloc(c + n, image + b->dispOff, cave + n, 0x2a, 0x2e);
  ok &= async_reloc(c + n, image + b->dispOff, cave + n, 0x35, 0x39);
  ok &= async_reloc(c + n, image + b->dispOff, cave + n, 0x42, 0x46);
  n += kAsyncDispLen;
  c[n] = 0xe9;
  ok &= async_rel(c + n, cave + n, image + b->fastExit);
  n += 5;
  if (n > kAsyncCaveLen) return false;

  // the stats path's early worker dispatch: straight to the wait site
  to[kAsyncStatsSkip] = image + w->off;

  for (int k = 0; k < kAsyncSites; k++) {
    const AsyncSite* s = &b->site[k];
    memset(outSite[k], 0x90, kAsyncMaxSite);
    outSite[k][0] = 0xe9;
    ok &= async_rel(outSite[k], image + s->off, to[k]);
  }
  return ok;
}

// ---- llrc ----

const char* const kLlrcImage[kLlrcImages] = {
    "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox",
    "/System/Library/PrivateFrameworks/VideoProcessing.framework/Versions/A/"
    "VideoProcessing",
    "/System/Library/PrivateFrameworks/AppleGVA.framework/Versions/A/AppleGVA",
    "/System/Library/Extensions/AMDRadeonVADriver2.bundle/Contents/MacOS/"
    "AMDRadeonVADriver2"};

// The same addresses, byte patterns and header slack, checked in the extracted
// images of every stable build: 14.8.9 (23J631), 15.8.2/15.8.3 (24H232/24H241),
// 26.7.3 (25G342), 26.7.4 (25G422) and 26.7.4 (25G429), and in the shared
// caches of 14.8.10 (23J643), 15.8.4/15.8.5 (24H326/24H350) and 26.7.5
// (25G450). The 14.8.9 VideoToolbox
// site is the same key lookup with another register and store; its jump lands
// on the flag's store at 0x7FF80F8CFF4C. 14.8.9 VideoProcessing forces its own
// jz to the common continuation at 0x7FF90A30361E. 15.8.2 and 15.8.3 are the
// same binary (same four UUIDs). 25G422 has the 25G429 code shapes at other
// addresses; its AppleGVA owner vtable is 0x7FFA413B0268.
static const LlrcBuild kLlrcBuilds[] = {
    {"14.8.9 (23J631), 14.8.10 (23J643)",
     {"8302B205-B77B-3775-BDE0-80D17E1AC060",   // VideoToolbox
      "C987BB49-6BDA-3222-AF6E-20CDE9235DEB",   // VideoProcessing
      "49FAB7CE-70CC-377E-8134-130B27851023",   // AppleGVA
      "C637BF67-BF58-39FE-937A-827486BE9BFB"},  // AMDRadeonVADriver2
     {
         // VideoToolbox VTCompressionSessionCreateWithOptions at
         // 0x7FF80F8CFEF0; the lea is the EnableLowLatencyRateControl lookup
         // and the jmp lands on the flag's store at 0x7FF80F8CFF4C.
         {{0x4c, 0x8b, 0xbd, 0xf0, 0xfe, 0xff, 0xff,  // mov r15,[rbp-110h]
           0x48, 0x8d, 0x05, 0xba, 0xe4, 0xd4, 0x32,  // lea rax, Enable..
           0x48, 0x8b, 0x30,                          // mov rsi, [rax]
           0x4c, 0x89, 0xff,                          // mov rdi, r15
           0xe8, 0xab, 0x50, 0x59},                   // call CFDictionaryGetValue
          7,
          {0xeb, 0x53},
          0x5c,
          {0x44, 0x89, 0xa5,  // mov [rbp-144h], r12d
           0xbc, 0xfe}},

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF90A3035AD
         {{0x4c, 0x89, 0xee,              // mov rsi, r13 (the key)
           0xe8, 0x1d, 0x8d, 0x1d, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x65,                    // jz +65h (no key: flag off)
           0x4c, 0x89, 0xe7,              // mov rdi, r12
           0x4c, 0x89, 0xee,              // mov rsi, r13
           0xe8, 0x38, 0x8d, 0x1d, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x65},
          0x71,
          {0x41, 0x80, 0xbe, 0xa2, 0x01}},  // cmpb [r14+1A2h], 0
     },
     0x7FFA00334768,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA00334DE1,  // call *0x118(%rbx) in the encoder's per-frame setup
     0x7FFA40017D38,  // Branch_Encoder1_AMD2 (ctor sub_7FFA00316338)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA00330F29(this + 0x1EF490, 0)
     0xF00,      // load commands end at 0xF00, __text starts at 0x1910
     0x7FFB033E21EC,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB40DD9D98,
     0x7FFB033EB9E4,
     0x920},  // load commands end at 0x920, __text starts at 0x1390
    {"15.8.4 / 15.8.5 (24H326 / 24H350)",
     {"F45CF792-AC95-3A6F-9E05-83BC8BD16A20",   // VideoToolbox
      "8631D0BE-8D53-3734-A28F-467B1D396580",   // VideoProcessing
      "9D5C46D8-9C72-3823-AF84-1DE09ED5E8EC",   // AppleGVA
      "942B1F75-A90A-3C92-A5B6-FA125FBB6AB4"},  // AMDRadeonVADriver2
     {
         // VideoToolbox at 0x7FF812CE0B95 (the encoder specification's
         // low-latency keys); the flag's store is at 0x7FF812CE0BE2.
         {{0x41, 0x89, 0xc6,                    // mov r14d, eax (Required..)
           0xeb, 0x03,                          // jmp +3
           0x45, 0x31, 0xf6,                    // xor r14d, r14d
           0x48, 0x8d, 0x05, 0x94, 0x75, 0x93,  // lea rax, EnableLowLatency..
           0x2e,                                //   RateControl
           0x48, 0x8b, 0x30,                    // mov rsi, [rax]
           0x4c, 0x89, 0xff,                    // mov rdi, r15
           0xe8, 0x71, 0xc8},                   // call CFDictionaryGetValue
          8,
          {0xeb, 0x43},
          0x4d,
          {0x44, 0x88, 0x33,  // mov [rbx], r14b (the flag's store)
           0x5b, 0x41}},      // pop rbx; pop r12

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF90E435538
         {{0x4c, 0x89, 0xfe,              // mov rsi, r15 (the key)
           0xe8, 0xc2, 0x20, 0x27, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x1f,                    // jz +1Fh (no key: flag off)
           0x4c, 0x89, 0xf7,              // mov rdi, r14
           0x4c, 0x89, 0xfe,              // mov rsi, r15
           0xe8, 0xdd, 0x20, 0x27, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x1f},
          0x2b,
          {0x31, 0xdb,          // xor ebx, ebx (the flag off)
           0x48, 0x8b, 0x05}},  // mov rax, [next key]
     },
     0x7FFA067284F0,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA06728B73,  // call *0x118(%rbx) in the encoder's per-frame setup
     0x7FFA40A26C78,  // Branch_Encoder1_AMD2 (ctor sub_7FFA0671384C)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA06727AAC(this + 0x1EF490, 0)
     0xEB0,      // load commands end at 0xEB0, __text starts at 0xF40
     0x7FFB0864A7E2,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB412B1E08,
     0x7FFB08653F20,
     0x968},  // load commands end at 0x968, __text starts at 0x9E0
    {"15.8.2 / 15.8.3 (24H232 / 24H241)",
     {"BDE8B3B5-A5DD-309C-A9BC-CD116D0D6DF6",   // VideoToolbox
      "7B6360AC-5775-3F01-B253-5F199DD57F7C",   // VideoProcessing
      "BCB9A0BE-8EB3-361A-B5B1-24767FFC1774",   // AppleGVA
      "5D90FED3-BCBF-3475-9F4B-8FC00026D3AB"},  // AMDRadeonVADriver2
     {
         // VideoToolbox at 0x7FF812CD5B95 (the encoder specification's
         // low-latency keys); the flag's store is at 0x7FF812CD5BE2.
         {{0x41, 0x89, 0xc6,                    // mov r14d, eax (Required..)
           0xeb, 0x03,                          // jmp +3
           0x45, 0x31, 0xf6,                    // xor r14d, r14d
           0x48, 0x8d, 0x05, 0xb4, 0x24, 0x94,  // lea rax, EnableLowLatency..
           0x2e,                                //   RateControl
           0x48, 0x8b, 0x30,                    // mov rsi, [rax]
           0x4c, 0x89, 0xff,                    // mov rdi, r15
           0xe8, 0x71, 0xc8},                   // call CFDictionaryGetValue
          8,
          {0xeb, 0x43},
          0x4d,
          {0x44, 0x88, 0x33,  // mov [rbx], r14b (the flag's store)
           0x5b, 0x41}},      // pop rbx; pop r12

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF90E423538
         {{0x4c, 0x89, 0xfe,              // mov rsi, r15 (the key)
           0xe8, 0x72, 0x20, 0x27, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x1f,                    // jz +1Fh (no key: flag off)
           0x4c, 0x89, 0xf7,              // mov rdi, r14
           0x4c, 0x89, 0xfe,              // mov rsi, r15
           0xe8, 0x8d, 0x20, 0x27, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x1f},
          0x2b,
          {0x31, 0xdb,          // xor ebx, ebx (the flag off)
           0x48, 0x8b, 0x05}},  // mov rax, [next key]
     },
     0x7FFA067224F0,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA06722B73,  // call *0x118(%rbx) in the encoder's per-frame setup
     0x7FFA40A26C28,  // Branch_Encoder1_AMD2 (ctor sub_7FFA0670D84C)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA06721AAC(this + 0x1EF490, 0)
     0xEB0,      // load commands end at 0xEB0, __text starts at 0xF40
     0x7FFB0864A7E2,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB412B1E08,
     0x7FFB08653F20,
     0x968},  // load commands end at 0x968, __text starts at 0x9E0
    {"26.7.3 (25G342)",
     {"4D2D150C-A1D1-32EC-A6A8-13644471BE15",   // VideoToolbox
      "3EE0D5DE-F382-3E55-B793-03DCA33EB76E",   // VideoProcessing
      "CC4FCC4C-C670-3359-A682-BCBAEA945214",   // AppleGVA
      "1181E2CA-31B3-3DF0-90E2-3AE70552D753"},  // AMDRadeonVADriver2
     {
         // VideoToolbox sub_7FF81584388F (reads the encoder specification's
         // low-latency keys) at 0x7FF8158438D4
         {{0x41, 0x89, 0xc6,                    // mov r14d, eax (Required..)
           0xeb, 0x03,                          // jmp +3
           0x45, 0x31, 0xf6,                    // xor r14d, r14d
           0x48, 0x8d, 0x05, 0x2d, 0xda, 0x09,  // lea rax, EnableLowLatency..
           0x2c,                                //   RateControl
           0x48, 0x8b, 0x30,                    // mov rsi, [rax]
           0x4c, 0x89, 0xff,                    // mov rdi, r15
           0xe8, 0x18, 0xe2},                   // call CFDictionaryGetValue
          8,
          {0xeb, 0x43},
          0x4d,
          {0x44, 0x88, 0x33,  // mov [rbx], r14b (the flag's store)
           0x5b, 0x41}},      // pop rbx; pop r12

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF912F7F985
         {{0x4c, 0x89, 0xee,              // mov rsi, r13 (the key)
           0xe8, 0x81, 0xe2, 0x27, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x1f,                    // jz +1Fh (no key: flag off)
           0x4c, 0x89, 0xf7,              // mov rdi, r14
           0x4c, 0x89, 0xee,              // mov rsi, r13
           0xe8, 0xa2, 0xe2, 0x27, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x1f},
          0x2b,
          {0x31, 0xdb,          // xor ebx, ebx (the flag off)
           0x48, 0x8b, 0x05}},  // mov rax, [next key]
     },
     0x7FFA0C629B44,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA0C62A1C7,  // in sub_7FFA0C629FD4 (the builder's per-frame setup)
     0x7FFA413A9978,  // Branch_Encoder1_AMD2 (ctor sub_7FFA0C60C84C)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA0C629AAC(this + 0x1EF490, 0)
     0xEB0,      // load commands end at 0xEB0, __text starts at 0xF40
     0x7FFB10B47956,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB41BE8E30,
     0x7FFB10B50FB4,
     0x968},  // load commands end at 0x968, __text starts at 0x9E0
    {"26.7.5 (25G450)",
     // the same four images as 25G429, but this cache holds VideoToolbox one
     // page
     // further and its data where it was, so the lea reads another distance
     {"77355447-71A9-3825-BC86-616EC46C91EC",   // VideoToolbox
      "01B6EC84-BB79-3897-94A3-DB6D8773A402",   // VideoProcessing
      "E962C685-2BFF-364F-992F-B65A127742A0",   // AppleGVA
      "888CDD0A-D948-3FA0-94F4-46D6B4CB01CA"},  // AMDRadeonVADriver2
     {
         // VideoToolbox at 0x7FF8158478D4; the flag's store is at
         // 0x7FF815847921.
         {{0x41, 0x89, 0xc6,                    // mov r14d, eax (Required..)
           0xeb, 0x03,                          // jmp +3
           0x45, 0x31, 0xf6,                    // xor r14d, r14d
           0x48, 0x8d, 0x05, 0xbd, 0x9a, 0x09,  // lea rax, EnableLowLatency..
           0x2c,                                //   RateControl
           0x48, 0x8b, 0x30,                    // mov rsi, [rax]
           0x4c, 0x89, 0xff,                    // mov rdi, r15
           0xe8, 0x18, 0xe2},                   // call CFDictionaryGetValue
          8,
          {0xeb, 0x43},
          0x4d,
          {0x44, 0x88, 0x33,  // mov [rbx], r14b (the flag's store)
           0x5b, 0x41}},      // pop rbx; pop r12

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF912F89985
         {{0x4c, 0x89, 0xee,              // mov rsi, r13 (the key)
           0xe8, 0x2d, 0xe3, 0x27, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x1f,                    // jz +1Fh (no key: flag off)
           0x4c, 0x89, 0xf7,              // mov rdi, r14
           0x4c, 0x89, 0xee,              // mov rsi, r13
           0xe8, 0x4e, 0xe3, 0x27, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x1f},
          0x2b,
          {0x31, 0xdb,          // xor ebx, ebx (the flag off)
           0x48, 0x8b, 0x05}},  // mov rax, [next key]
     },
     0x7FFA0C676B44,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA0C6771C7,  // in sub_7FFA0C676FD4 (the builder's per-frame setup)
     0x7FFA413B02B8,  // Branch_Encoder1_AMD2 (ctor sub_7FFA0C65984C)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA0C676AAC(this + 0x1EF490, 0)
     0xEB0,      // load commands end at 0xEB0, __text starts at 0xF40
     0x7FFB10B47956,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB41BE8E30,
     0x7FFB10B50FB4,
     0x968},  // load commands end at 0x968, __text starts at 0x9E0
    {"26.7.4 (25G429)",
     {"77355447-71A9-3825-BC86-616EC46C91EC",   // VideoToolbox
      "01B6EC84-BB79-3897-94A3-DB6D8773A402",   // VideoProcessing
      "E962C685-2BFF-364F-992F-B65A127742A0",   // AppleGVA
      "888CDD0A-D948-3FA0-94F4-46D6B4CB01CA"},  // AMDRadeonVADriver2
     {
         // VideoToolbox sub_7FF81584688F (reads the encoder specification's
         // low-latency keys) at 0x7FF8158468D4
         {{0x41, 0x89, 0xc6,                    // mov r14d, eax (Required..)
           0xeb, 0x03,                          // jmp +3
           0x45, 0x31, 0xf6,                    // xor r14d, r14d
           0x48, 0x8d, 0x05, 0xbd, 0xaa, 0x09,  // lea rax, EnableLowLatency..
           0x2c,                                //   RateControl
           0x48, 0x8b, 0x30,                    // mov rsi, [rax]
           0x4c, 0x89, 0xff,                    // mov rdi, r15
           0xe8, 0x18, 0xe2},                   // call CFDictionaryGetValue
          8,
          {0xeb, 0x43},
          0x4d,
          {0x44, 0x88, 0x33,  // mov [rbx], r14b (the flag's store)
           0x5b, 0x41}},      // pop rbx; pop r12

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF912F89985
         {{0x4c, 0x89, 0xee,              // mov rsi, r13 (the key)
           0xe8, 0x2d, 0xe3, 0x27, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x1f,                    // jz +1Fh (no key: flag off)
           0x4c, 0x89, 0xf7,              // mov rdi, r14
           0x4c, 0x89, 0xee,              // mov rsi, r13
           0xe8, 0x4e, 0xe3, 0x27, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x1f},
          0x2b,
          {0x31, 0xdb,          // xor ebx, ebx (the flag off)
           0x48, 0x8b, 0x05}},  // mov rax, [next key]
     },
     0x7FFA0C676B44,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA0C6771C7,  // in sub_7FFA0C676FD4 (the builder's per-frame setup)
     0x7FFA413B02B8,  // Branch_Encoder1_AMD2 (ctor sub_7FFA0C65984C)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA0C676AAC(this + 0x1EF490, 0)
     0xEB0,      // load commands end at 0xEB0, __text starts at 0xF40
     0x7FFB10B47956,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB41BE8E30,
     0x7FFB10B50FB4,
     0x968},  // load commands end at 0x968, __text starts at 0x9E0
    {"26.7.4 (25G422)",
     {"D9520D62-3FA5-368F-A563-CE92B319E44D",   // VideoToolbox
      "A3828DC1-1253-3CDF-94C5-1C871734F361",   // VideoProcessing
      "392C7A0E-CF7C-323E-A088-4B4A1E744EDF",   // AppleGVA
      "F7D8F584-9EC1-39DB-857C-769697294957"},  // AMDRadeonVADriver2
     {
         // VideoToolbox at 0x7FF8158448D4; the flag's store is at
         // 0x7FF815844921.
         {{0x41, 0x89, 0xc6,                    // mov r14d, eax (Required..)
           0xeb, 0x03,                          // jmp +3
           0x45, 0x31, 0xf6,                    // xor r14d, r14d
           0x48, 0x8d, 0x05, 0x6d, 0xca, 0x09,  // lea rax, EnableLowLatency..
           0x2c,                                //   RateControl
           0x48, 0x8b, 0x30,                    // mov rsi, [rax]
           0x4c, 0x89, 0xff,                    // mov rdi, r15
           0xe8, 0x18, 0xe2},                   // call CFDictionaryGetValue
          8,
          {0xeb, 0x43},
          0x4d,
          {0x44, 0x88, 0x33,  // mov [rbx], r14b (the flag's store)
           0x5b, 0x41}},      // pop rbx; pop r12

         // VideoProcessing VCPRateControlSessionCreate at 0x7FF912F87985
         {{0x4c, 0x89, 0xee,              // mov rsi, r13 (the key)
           0xe8, 0x81, 0xe2, 0x27, 0x00,  // call CFDictionaryContainsKey
           0x84, 0xc0,                    // test al, al
           0x74, 0x1f,                    // jz +1Fh (no key: flag off)
           0x4c, 0x89, 0xf7,              // mov rdi, r14
           0x4c, 0x89, 0xee,              // mov rsi, r13
           0xe8, 0xa2, 0xe2, 0x27, 0x00,  // call CFDictionaryGetValue
           0x48},
          10,
          {0xeb, 0x1f},
          0x2b,
          {0x31, 0xdb,          // xor ebx, ebx (the flag off)
           0x48, 0x8b, 0x05}},  // mov rax, [next key]
     },
     0x7FFA0C675B44,
     {0x55,                                      // push rbp
      0x48, 0x89, 0xe5,                          // mov rbp, rsp
      0x8b, 0x46, 0x08,                          // mov eax, [rsi+8] (frame QP)
      0x89, 0x47, 0x10,                          // mov [rdi+10h], eax
      0x89, 0x57, 0x04,                          // mov [rdi+4], edx
      0xc7, 0x07, 0x00, 0x00, 0x00, 0x00,        // mov dword [rdi], 0 (none)
      0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00,  // mov dword [rdi+8], 14
      0xff, 0xc9,                                // dec ecx
      0x89, 0x4f, 0x3c,                          // mov [rdi+3Ch], ecx
      0x5d, 0xc3},                               // pop rbp; ret
     0x7FFA0C6761C7,  // call *0x118(%rbx) in the encoder's per-frame setup
     0x7FFA413B0268,  // Branch_Encoder1_AMD2 (ctor sub_7FFA0C65984C)
     "20Branch_Encoder1_AMD2",
     -0x1EF490,  // its builder: sub_7FFA0C676AAC(this + 0x1EF490, 0)
     0xEB0,      // load commands end at 0xEB0, __text starts at 0xF40
     0x7FFB10B47956,
     {0x55,                                // push rbp
      0x48, 0x89, 0xe5,                    // mov rbp, rsp
      0x41, 0x57, 0x41, 0x56, 0x41, 0x54,  // push r15; push r14; push r12
      0x53,                                // push rbx
      0x48, 0x89, 0xfb,                    // mov rbx, rdi
      0x4c, 0x8b, 0x66, 0x20,              // mov r12, [rsi+20h]
      0x85, 0xc9,                          // test ecx, ecx
      0x74, 0x20,                          // jz
      0x49, 0x8b, 0x94, 0x24, 0x28},       // mov rdx, [r12+328h]
     0x7FFB41BE8E30,
     0x7FFB10B50FB4,
     0x968},  // load commands end at 0x968, __text starts at 0x9E0
};
const LlrcBuild* llrc_build(const char* const uuid[kLlrcImages],
                            const LlrcBuild* after) {
  for (size_t i = after ? (size_t)(after - kLlrcBuilds) + 1 : 0;
       i < sizeof(kLlrcBuilds) / sizeof(kLlrcBuilds[0]); i++) {
    bool all = true;
    for (int k = 0; k < kLlrcImages && all; k++)
      all = uuid[k] && !strcmp(kLlrcBuilds[i].uuid[k], uuid[k]);
    if (all) return &kLlrcBuilds[i];
  }
  return NULL;
}
const LlrcBuild* llrc_build_at(size_t i) {
  return i < sizeof(kLlrcBuilds) / sizeof(kLlrcBuilds[0]) ? &kLlrcBuilds[i]
                                                          : NULL;
}

// Cave A, assembled from:
//   mov eax, [rsi+8]; mov [rdi+10h], eax; mov [rdi+4], edx   the original
//   mov dword [rdi], 0; mov dword [rdi+8], 14                 fill function
//   dec ecx; mov [rdi+3Ch], ecx
//   cmp dword [rbx+ownerOff], <low 32 bits of the owner vtable>
//   jne done
//   mov eax, [rbx-16Ch]            target bit/s (follows AverageBitRate)
//   cmp eax, 10000; jb done; cmp eax, 1000000000; ja done
//   cvtss2si ecx, [rbx-168h]       frame rate, rounded
//   cmp ecx, 1; jl done; cmp ecx, 240; jg done
//   mov dword [rdi], 1             mode 1: the driver sends CBR (method 3)
//   mov [rdi+1Ch], eax; mov [rdi+20h], eax       target, peak
//   mov [rdi+24h], ecx; mov dword [rdi+28h], 1   frame rate num/den
//   xor edx, edx; div ecx; mov [rdi+2Ch], eax    VBV = one frame of bits
//   mov dword [rdi+30h], 64        initial VBV level 64/64
//   mov dword [rdi+48h], 10; mov dword [rdi+4Ch], 51   QP 10..51
//   mov dword [rdi+5Ch], 1         enforce HRD
//   done: ret
enum { kCaveAOwnerDisp = 0x1d, kCaveAOwnerImm = 0x21 };
static const uint8_t kCaveA[kLlrcCaveALen] = {
    0x8b, 0x46, 0x08, 0x89, 0x47, 0x10, 0x89, 0x57, 0x04, 0xc7, 0x07, 0x00,
    0x00, 0x00, 0x00, 0xc7, 0x47, 0x08, 0x0e, 0x00, 0x00, 0x00, 0xff, 0xc9,
    0x89, 0x4f, 0x3c, 0x81, 0xbb, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x75, 0x62, 0x8b, 0x83, 0x94, 0xfe, 0xff, 0xff, 0x3d, 0x10, 0x27,
    0x00, 0x00, 0x72, 0x55, 0x3d, 0x00, 0xca, 0x9a, 0x3b, 0x77, 0x4e, 0xf3,
    0x0f, 0x2d, 0x8b, 0x98, 0xfe, 0xff, 0xff, 0x83, 0xf9, 0x01, 0x7c, 0x41,
    0x81, 0xf9, 0xf0, 0x00, 0x00, 0x00, 0x7f, 0x39, 0xc7, 0x07, 0x01, 0x00,
    0x00, 0x00, 0x89, 0x47, 0x1c, 0x89, 0x47, 0x20, 0x89, 0x4f, 0x24, 0xc7,
    0x47, 0x28, 0x01, 0x00, 0x00, 0x00, 0x31, 0xd2, 0xf7, 0xf1, 0x89, 0x47,
    0x2c, 0xc7, 0x47, 0x30, 0x40, 0x00, 0x00, 0x00, 0xc7, 0x47, 0x48, 0x0a,
    0x00, 0x00, 0x00, 0xc7, 0x47, 0x4c, 0x33, 0x00, 0x00, 0x00, 0xc7, 0x47,
    0x5c, 0x01, 0x00, 0x00, 0x00, 0xc3};

// Cave B (rdi = the data processor, rsi = the command, ecx = "done"):
//   mov rax, [rsi+20h]; mov rax, [rax+328h]   GVA's per-frame block, its RC
//   cmp dword [rax], 0; je tail                config (cave A's): mode none?
//   mov r8, [rdi+30h]                          Vcn3Encoder
//   mov r9, [r8+458h]                          its AVC packet store
//   mov dword [r9+0A8h], 30                    per-picture QP
//   and dword [r9+0B8h], 0                     filler data off
//   mov r10d, [rax+1Ch]; cmp r10d, [r9+88h]    target == layer init target?
//   je tail
//   xor ecx, ecx                               no: full path (configs 12,
//   mov byte [r8+514h], 0                      13, 14, 16) and packets 6, 7, 9
//   tail: jmp setupHwRateControlParam          (rel32 filled in)
static const uint8_t kCaveB[kLlrcCaveBLen] = {
    0x48, 0x8b, 0x46, 0x20, 0x48, 0x8b, 0x80, 0x28, 0x03, 0x00, 0x00,
    0x83, 0x38, 0x00, 0x74, 0x35, 0x4c, 0x8b, 0x47, 0x30, 0x4d, 0x8b,
    0x88, 0x58, 0x04, 0x00, 0x00, 0x41, 0xc7, 0x81, 0xa8, 0x00, 0x00,
    0x00, 0x1e, 0x00, 0x00, 0x00, 0x41, 0x83, 0xa1, 0xb8, 0x00, 0x00,
    0x00, 0x00, 0x44, 0x8b, 0x50, 0x1c, 0x45, 0x3b, 0x91, 0x88, 0x00,
    0x00, 0x00, 0x74, 0x0a, 0x31, 0xc9, 0x41, 0xc6, 0x80, 0x14, 0x05,
    0x00, 0x00, 0x00, 0xe9, 0x00, 0x00, 0x00, 0x00};

void llrc_cave_a(const LlrcBuild* b, uint64_t slide,
                 uint8_t out[kLlrcCaveALen]) {
  memcpy(out, kCaveA, kLlrcCaveALen);
  uint32_t vt = (uint32_t)(b->ownerVt + slide);
  memcpy(out + kCaveAOwnerDisp, &b->ownerOff, 4);
  memcpy(out + kCaveAOwnerImm, &vt, 4);
}

static bool put_rel32(uint8_t* at, uint64_t end, uint64_t to) {
  int64_t d = (int64_t)(to - end);
  if (d != (int32_t)d) return false;
  int32_t v = (int32_t)d;
  memcpy(at, &v, 4);
  return true;
}

bool llrc_cave_b(uint64_t caveB, uint64_t setup, uint8_t out[kLlrcCaveBLen]) {
  memcpy(out, kCaveB, kLlrcCaveBLen);
  return put_rel32(out + kLlrcCaveBLen - 4, caveB + kLlrcCaveBLen, setup);
}

bool llrc_jump(uint64_t from, uint64_t to, uint8_t out[kLlrcJumpLen]) {
  out[0] = 0xe9;
  return put_rel32(out + 1, from + kLlrcJumpLen, to);
}

int llrc_client_state(const LlrcClientSite* s, const uint8_t cur[kLlrcFindLen],
                      const uint8_t tgt[kLlrcTgtLen]) {
  if (memcmp(tgt, s->tgt, kLlrcTgtLen) != 0 ||
      memcmp(cur, s->find, s->off) != 0 ||
      memcmp(cur + s->off + 2, s->find + s->off + 2,
             kLlrcFindLen - s->off - 2) != 0)
    return -1;
  if (!memcmp(cur + s->off, s->find + s->off, 2)) return 0;
  return memcmp(cur + s->off, s->repl, 2) ? -1 : 1;
}

// The structure each client site must have on top of its exact bytes.
static const char* llrc_client_shape(int k, const LlrcClientSite* s) {
  if (s->off + 2 > kLlrcFindLen || s->repl[0] != 0xeb ||
      s->off + 2 + s->repl[1] != s->tgtDist || s->tgtDist < kLlrcFindLen)
    return "bad client table entry";
  const uint8_t* f = s->find + s->off;
  if (k == 0 && !(f[0] == 0x48 && f[1] == 0x8d && f[2] == 0x05))
    return "VideoToolbox site is not a rip-relative lea";
  if (k == 1 && !(f[0] == 0x74 && f[1] == s->repl[1]))
    return "VideoProcessing site is not the jz the jmp replaces";
  return NULL;
}

// __TEXT's vmaddr, __text's address and size, the end of the load commands
// (offset in the image) and the UUID of an image in memory.
typedef struct {
  uint64_t textSeg, text, textSize, lcEnd;
  char uuid[40];
} LlrcImageInfo;
static bool llrc_image(uint64_t addr, LlrcMap map, void* ctx,
                       LlrcImageInfo* in) {
  const struct mach_header_64* mh =
      (const void*)map(ctx, addr, sizeof(struct mach_header_64));
  if (!mh || mh->magic != MH_MAGIC_64 || mh->sizeofcmds > 0x10000) return false;
  const uint8_t* p =
      map(ctx, addr, sizeof(struct mach_header_64) + mh->sizeofcmds);
  if (!p) return false;
  const uint8_t *c0 = p + sizeof(*mh), *end = c0 + mh->sizeofcmds;
  memset(in, 0, sizeof(*in));
  in->lcEnd = sizeof(*mh) + mh->sizeofcmds;
  const uint8_t* c = c0;
  for (uint32_t i = 0; i < mh->ncmds && c + sizeof(struct load_command) <= end;
       i++) {
    const struct load_command* lc = (const void*)c;
    if (lc->cmdsize < sizeof(*lc) || c + lc->cmdsize > end) return false;
    if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
      const uint8_t* u = ((const struct uuid_command*)lc)->uuid;
      snprintf(in->uuid, sizeof(in->uuid),
               "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%"
               "02X%02X",
               u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9],
               u[10], u[11], u[12], u[13], u[14], u[15]);
    } else if (lc->cmd == LC_SEGMENT_64) {
      const struct segment_command_64* sg = (const void*)lc;
      if (!strcmp(sg->segname, "__TEXT")) in->textSeg = sg->vmaddr;
      const struct section_64* sec = (const void*)(sg + 1);
      for (uint32_t j = 0;
           j < sg->nsects && (const uint8_t*)(sec + j + 1) <= c + lc->cmdsize;
           j++)
        if (!strcmp(sec[j].segname, "__TEXT") &&
            !strcmp(sec[j].sectname, "__text")) {
          in->text = sec[j].addr;
          in->textSize = sec[j].size;
        }
    }
    c += lc->cmdsize;
  }
  return in->uuid[0] && in->text && in->textSeg && in->text > in->textSeg;
}

// How many times pat occurs in __text (slid address `text`), *at = the last.
static size_t llrc_count(const uint8_t* t, uint64_t size, uint64_t text,
                         const uint8_t* pat, size_t len, uint64_t* at) {
  size_t m = 0;
  for (uint64_t i = 0; i + len <= size; i++)
    if (t[i] == pat[0] && !memcmp(t + i, pat, len)) {
      m++;
      *at = text + i;
    }
  return m;
}

static bool llrc_slack_zero(const uint8_t* p, size_t n) {
  for (size_t i = 0; i < n; i++)
    if (p[i]) return false;
  return true;
}

const LlrcBuild* llrc_locate(const LlrcBuild* b,
                             const uint64_t img[kLlrcImages], uint64_t slide,
                             LlrcMap map, void* ctx, LlrcSites* out, char* why,
                             size_t whyLen) {
  static const char* const name[kLlrcImages] = {
      "VideoToolbox", "VideoProcessing", "AppleGVA", "AMDRadeonVADriver2"};
  LlrcImageInfo in[kLlrcImages];
  const uint8_t* text[kLlrcImages];
  memset(out, 0, sizeof(*out));
  out->slide = slide;
  for (int k = 0; k < kLlrcImages; k++) {
    if (!img[k] || !llrc_image(img[k], map, ctx, &in[k])) {
      snprintf(why, whyLen, "%s: cannot read its load commands", name[k]);
      return NULL;
    }
    if (strcmp(in[k].uuid, b->uuid[k]) != 0) {
      snprintf(why, whyLen, "%s build %s is not a validated build", name[k],
               in[k].uuid);
      return NULL;
    }
    if (img[k] != in[k].textSeg + slide ||
        !(text[k] = map(ctx, in[k].text + slide, in[k].textSize))) {
      snprintf(why, whyLen, "%s: __text not readable", name[k]);
      return NULL;
    }
  }
  // client sites
  for (int k = 0; k < kLlrcClientSites; k++) {
    const LlrcClientSite* s = &b->client[k];
    const char* bad = llrc_client_shape(k, s);
    uint64_t at = 0;
    size_t m = bad ? 0
                   : llrc_count(text[k], in[k].textSize, in[k].text + slide,
                                s->find, kLlrcFindLen, &at);
    const uint8_t* t = m == 1 ? map(ctx, at + s->tgtDist, kLlrcTgtLen) : NULL;
    if (bad || m != 1 || !t || memcmp(t, s->tgt, kLlrcTgtLen) != 0 ||
        at + s->tgtDist + kLlrcTgtLen > in[k].text + slide + in[k].textSize) {
      if (bad)
        snprintf(why, whyLen, "%s", bad);
      else if (m != 1)
        snprintf(why, whyLen, "%s: site found %zu times, expected once",
                 name[k], m);
      else
        snprintf(why, whyLen, "%s: the jump target holds other bytes", name[k]);
      return NULL;
    }
    out->client[k] = at;
  }
  // AppleGVA: the fill function, its only caller, the encoder class, cave A
  {
    const LlrcImageInfo* g = &in[2];
    uint64_t at = 0;
    static const uint8_t call[6] = {0xff, 0x93, 0x18, 0x01, 0x00, 0x00};
    uint64_t callAt = 0;
    size_t m = llrc_count(text[2], g->textSize, g->text + slide, b->fill,
                          kLlrcFillLen, &at);
    size_t mc = llrc_count(text[2], g->textSize, g->text + slide, call,
                           sizeof(call), &callAt);
    if (m != 1 || at != b->fillVm + slide) {
      snprintf(why, whyLen,
               "AppleGVA: fill function found %zu times, expected once at "
               "0x%llx",
               m, (unsigned long long)(b->fillVm + slide));
      return NULL;
    }
    if (mc != 1 || callAt != b->callVm + slide) {
      snprintf(why, whyLen,
               "AppleGVA: call [rbx+118h] found %zu times, expected once at "
               "0x%llx",
               mc, (unsigned long long)(b->callVm + slide));
      return NULL;
    }
    // the owner class: vtable - 8 holds its type info, whose name is checked
    const uint8_t* vtm = map(ctx, b->ownerVt + slide - 8, 8);
    uint64_t ti = 0, nm = 0;
    const uint8_t* tim = NULL;
    const char* str = NULL;
    size_t nl = strlen(b->ownerName) + 1;
    if (vtm) memcpy(&ti, vtm, 8);
    if (ti) tim = map(ctx, ti + 8, 8);
    if (tim) memcpy(&nm, tim, 8);
    if (nm) str = (const char*)map(ctx, nm & 0x7fffffffffffffffull, nl);
    if (!str || memcmp(str, b->ownerName, nl) != 0) {
      snprintf(why, whyLen, "AppleGVA: the encoder class is not %s",
               b->ownerName);
      return NULL;
    }
    uint64_t textOff = g->text - g->textSeg;
    const uint8_t* slack = b->caveA < textOff
                               ? map(ctx, img[2] + b->caveA, textOff - b->caveA)
                               : NULL;
    if (b->caveA < g->lcEnd || b->caveA + kLlrcCaveALen > textOff || !slack ||
        !llrc_slack_zero(slack, textOff - b->caveA)) {
      snprintf(why, whyLen, "AppleGVA: no free space after the load commands");
      return NULL;
    }
    out->fill = at;
    out->caveA = img[2] + b->caveA;
  }
  // the driver: setupHwRateControlParam, the vtable, cave B
  {
    const LlrcImageInfo* v = &in[3];
    uint64_t at = 0, slot = 0, scp = 0;
    size_t m = llrc_count(text[3], v->textSize, v->text + slide, b->setup,
                          kLlrcSetupLen, &at);
    const uint8_t* sm = map(ctx, b->vtVm + slide + kLlrcSlotOff, 8);
    const uint8_t* cm = map(ctx, b->vtVm + slide + kLlrcScpOff, 8);
    if (sm) memcpy(&slot, sm, 8);
    if (cm) memcpy(&scp, cm, 8);
    if (m != 1 || at != b->setupVm + slide) {
      snprintf(why, whyLen,
               "AMDRadeonVADriver2: setupHwRateControlParam found %zu times, "
               "expected once at 0x%llx",
               m, (unsigned long long)(b->setupVm + slide));
      return NULL;
    }
    if (slot != at || scp != b->scpVm + slide) {
      snprintf(why, whyLen,
               "AMDRadeonVADriver2: the AVC data processor's vtable holds "
               "other functions");
      return NULL;
    }
    uint64_t textOff = v->text - v->textSeg;
    const uint8_t* slack = b->caveB < textOff
                               ? map(ctx, img[3] + b->caveB, textOff - b->caveB)
                               : NULL;
    if (b->caveB < v->lcEnd || b->caveB + kLlrcCaveBLen > textOff || !slack ||
        !llrc_slack_zero(slack, textOff - b->caveB)) {
      snprintf(why, whyLen,
               "AMDRadeonVADriver2: no free space after the load commands");
      return NULL;
    }
    out->setup = at;
    out->caveB = img[3] + b->caveB;
    out->slot = b->vtVm + slide + kLlrcSlotOff;
    out->scpSlot = b->vtVm + slide + kLlrcScpOff;
  }
  uint8_t tmp[kLlrcCaveBLen];
  if (!llrc_cave_b(out->caveB, out->setup, tmp) ||
      !llrc_jump(out->fill, out->caveA, tmp)) {
    snprintf(why, whyLen, "a jump into a cave does not fit in 32 bits");
    return NULL;
  }
  return b;
}

// ---- llrc apps ----

static const LlrcApp kLlrcApps[] = {
    // Chrome's GPU process (com.google.Chrome.helper) creates the encoder
    {"chrome", "EQHXZ8M8AV", "com.google.Chrome"},
    // discord_voice.node runs in "Discord Helper (Renderer)"
    // (com.hnc.Discord.helper.Renderer); the app itself lives in
    // ~/Library/Application Support/discord/app-<version>/Discord.app
    {"discord", "53Q6R32WPB", "com.hnc.Discord"},
    // the Mac Catalyst app (WhatsApp.app, net.whatsapp.WhatsApp)
    {"whatsapp", "57T9237FN3", "net.whatsapp.WhatsApp"},
};
const LlrcApp* llrc_known_app(const char* name) {
  for (size_t i = 0; i < sizeof(kLlrcApps) / sizeof(kLlrcApps[0]); i++)
    if (!strcmp(kLlrcApps[i].name, name)) return &kLlrcApps[i];
  return NULL;
}

static bool llrc_id_ok(const char* s, size_t n) {
  bool dot = false;
  if (n == 0 || s[0] == '.' || s[n - 1] == '.') return false;
  for (size_t i = 0; i < n; i++) {
    char c = s[i];
    if (c == '.') {
      if (i && s[i - 1] == '.') return false;
      dot = true;
    } else if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                 (c >= '0' && c <= '9') || c == '-' || c == '_'))
      return false;
  }
  return dot;
}

int llrc_parse_apps(const char* list, LlrcAppList* out, char* why,
                    size_t whyLen) {
  memset(out, 0, sizeof(*out));
  if (!list || !*list) {
    snprintf(why, whyLen, "the app list is empty");
    return -1;
  }
  const char* p = list;
  for (;;) {
    const char* e = strchr(p, ',');
    size_t n = e ? (size_t)(e - p) : strlen(p);
    char tok[kLlrcMaxId];
    if (n == 0 || n >= sizeof(tok)) {
      snprintf(why, whyLen,
               n ? "an app name is too long" : "an empty app name");
      return -1;
    }
    memcpy(tok, p, n);
    tok[n] = 0;
    const LlrcApp* k = llrc_known_app(tok);
    if (!k && !llrc_id_ok(tok, n)) {
      snprintf(why, whyLen,
               "unknown app '%s' (use chrome, discord, whatsapp or a "
               "code-signing identifier such as com.brave.Browser)",
               tok);
      return -1;
    }
    // Apple's own processes are never llrc apps: an identifier such as
    // com.apple would cover every system process
    if (!k && (!strcmp(tok, "com.apple") || !strncmp(tok, "com.apple.", 10))) {
      snprintf(why, whyLen, "'%s': Apple's own processes cannot be llrc apps",
               tok);
      return -1;
    }
    bool dup = false;
    for (int i = 0; i < out->n; i++)
      dup = dup || !strcmp(out->app[i].id, k ? k->id : tok);
    if (!dup) {
      if (out->n == kLlrcMaxApps) {
        snprintf(why, whyLen, "more than %d apps", kLlrcMaxApps);
        return -1;
      }
      if (k)
        out->app[out->n] = *k;
      else {
        memcpy(out->store[out->n], tok, n + 1);
        out->app[out->n] =
            (LlrcApp){out->store[out->n], NULL, out->store[out->n]};
      }
      out->n++;
    }
    if (!e) break;
    p = e + 1;
  }
  return 0;
}

const LlrcApp* llrc_match(const LlrcAppList* l, const char* id,
                          const char* team) {
  if (!id) return NULL;
  for (int i = 0; i < l->n; i++) {
    const LlrcApp* a = &l->app[i];
    size_t n = strlen(a->id);
    if (strncmp(id, a->id, n) != 0 || (id[n] != 0 && id[n] != '.')) continue;
    if (a->team && (!team || strcmp(team, a->team) != 0)) continue;
    return a;
  }
  return NULL;
}

// ---- controls: HEVC intra refresh ----
static const uint8_t kControlsSetterOrig[6] = {0x55, 0x48, 0x89, 0xe5,
                                                0x41, 0x57};
static const ControlsBuild kControlsBuilds[kControlsBuildCount] = {
    {"26.7.4 (25G429), 26.7.5 (25G450)", "E64B9957-1F58-3134-94D3-A16B74AB2C03",
     0x47AF, 0xA532, 0x333C8, 0x333E8, 0x33460},
    {"26.7.4 (25G422)", "01F6B94A-A77D-3549-B18B-CBA81F4630B3", 0x47AF, 0xA532,
     0x333C8, 0x333E8, 0x33460},
    {"26.7.3 (25G342)", "D2B848E1-ACD9-396B-8948-0882C65F601F", 0x47AF, 0xA532,
     0x333C8, 0x333E8, 0x33460},
    {"15.8.4 (24H326), 15.8.5 (24H350)", "BD9B4E83-2270-3E43-8187-C83BB3C7E50C",
     0x48BC, 0xA6C8, 0x333C8, 0x333E8, 0x33460},
    {"15.8.2 (24H232), 15.8.3 (24H241)", "FD24EB7C-0B0E-3438-A43B-133E93E94EFA",
     0x48BC, 0xA6C8, 0x333C8, 0x333E8, 0x33460},
    {"14.8.9 (23J631), 14.8.10 (23J643)",
     "0FD1FA9F-5DF9-3E5F-A316-21AF738EBBAD", 0x501B, 0xAD12, 0x340A0, 0x340C0,
     0x34138},
};

const ControlsBuild* controls_build(const char* uuid) {
  for (size_t i = 0; i < kControlsBuildCount; i++)
    if (!strcmp(kControlsBuilds[i].uuid, uuid)) return &kControlsBuilds[i];
  return NULL;
}

const ControlsBuild* controls_build_at(size_t i) {
  return i < kControlsBuildCount ? &kControlsBuilds[i] : NULL;
}

bool controls_check(const ControlsBuild* b, const uint8_t* image, size_t size,
                    char* why, size_t whyLen) {
  if (!b || b->setterOff + 6 > size ||
      memcmp(image + b->setterOff, kControlsSetterOrig, 6) != 0) {
    snprintf(why, whyLen,
             "HEVC plug-in: the controls setter bytes differ at 0x%x",
             b ? b->setterOff : 0);
    return false;
  }
  if (b->setupOff + sizeof(kControlsOrig) > size ||
      memcmp(image + b->setupOff, kControlsOrig, sizeof(kControlsOrig)) != 0) {
    snprintf(why, whyLen,
             "HEVC plug-in: the controls serializer bytes differ at 0x%x",
             b->setupOff);
    return false;
  }
  return true;
}

static bool controls_fix(uint8_t* code, uint32_t placeholder, uint64_t target,
                         uint64_t cave, int want) {
  int seen = 0;
  for (size_t i = 0; i + 4 <= kControlsCodeLen; i++) {
    uint32_t v;
    memcpy(&v, code + i, 4);
    if (v != placeholder) continue;
    int64_t d = (int64_t)target - (int64_t)(cave + i + 4);
    if (d != (int32_t)d) return false;
    int32_t x = (int32_t)d;
    memcpy(code + i, &x, 4);
    seen++;
  }
  return seen == want;
}

// One RIP-relative displacement with `post` extra bytes (an immediate) before
// the next instruction.
static bool controls_fix_at(uint8_t* code, size_t off, uint64_t target,
                            uint64_t cave, size_t post) {
  int64_t d = (int64_t)target - (int64_t)(cave + off + 4 + post);
  if (d != (int32_t)d) return false;
  int32_t x = (int32_t)d;
  memcpy(code + off, &x, 4);
  return true;
}

bool controls_make(const ControlsBuild* b, uint64_t image, uint64_t cave,
                   uint8_t outCode[kControlsCodeLen],
                   uint8_t outData[kControlsDataLen]) {
  if (!b) return false;
  memset(outCode, 0xCC, kControlsCodeLen);
  memset(outData, 0, kControlsDataLen);
  memcpy(outCode, kControlsTemplate, sizeof(kControlsTemplate));
  memcpy(outCode + 0x280, kControlsOrig, sizeof(kControlsOrig));
  // Carrier keys VideoToolbox already forwards to the plug-in setter.  A
  // control command is a magic AverageBitRate value; other values pass through.
  static const char* const names[3] = {
      "AverageBitRate",
      "ContentLightLevelInfo",
      "DataRateLimits",
  };
  for (int i = 0; i < 3; i++) {
    size_t n = strlen(names[i]) + 1;
    if (n > 0x40) return false;
    memcpy(outData + 0x40 + i * 0x40, names[i], n);
  }
  const uint64_t data = cave + kControlsDataOff;
  bool ok = true;
  ok &= controls_fix(outCode, 0x4A1B2C01, image + b->gotEqual, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C02, image + b->gotNumGet, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C03, image + b->gotStrCreate, cave, 3);
  ok &= controls_fix(outCode, 0x4A1B2C31, data + 0x00, cave, 3);
  ok &= controls_fix(outCode, 0x4A1B2C32, data + 0x08, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C33, data + 0x10, cave, 1);
  // The two cmp [rip+disp], 0 instructions have an imm8 after the
  // displacement; fix their displacements again with that extra byte.
  ok &= outCode[0x12] == 0x48 && outCode[0x13] == 0x83 &&
        outCode[0x14] == 0x3D && outCode[0x19] == 0x00;
  ok &= controls_fix_at(outCode, 0x15, data + 0x00, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C43, data + 0x20, cave, 2);
  ok &= outCode[0x1A0] == 0x83 && outCode[0x1A1] == 0x3D &&
        outCode[0x1A6] == 0x00;
  ok &= controls_fix_at(outCode, 0x1A2, data + 0x20, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C44, data + 0x20, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C41, data + 0x24, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C42, data + 0x28, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C45, data + 0x40, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C46, data + 0x80, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C47, data + 0xC0, cave, 1);
  ok &= controls_fix(outCode, 0x4A1B2C99, image + b->setterOff + 6, cave, 1);
  return ok;
}
