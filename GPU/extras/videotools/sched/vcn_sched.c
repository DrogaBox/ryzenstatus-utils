// Cleanroom VCN0/VCN1 hardware capability table and instance scheduler.

#include "vcn_sched.h"

#include <string.h>

bool vcn_device_caps_for_pci(uint32_t pciDeviceId, VcnDeviceCaps* out) {
  if (!out) return false;
  memset(out, 0, sizeof(*out));

  // Navi 21 (RX 6800 / 6800 XT / 6900 XT / W6800): VCN 3.0 dual-instance.
  // VCN0 supports AV1 + all codecs; VCN1 supports H.264/HEVC/VP9/encode only.
  if ((pciDeviceId & 0xFFF0u) == 0x73A0u || pciDeviceId == 0x73BFu) {
    out->ipGen = VCN_IP_VCN3;
    out->family = "Navi 21 (VCN 3.0)";
    out->numInstances = 2u;
    out->vcn0CodecMask = VCN_CODEC_H264_DEC | VCN_CODEC_HEVC_DEC |
                         VCN_CODEC_VP9_DEC | VCN_CODEC_AV1_DEC |
                         VCN_CODEC_JPEG_DEC | VCN_CODEC_LEGACY_DEC |
                         VCN_CODEC_H264_ENC | VCN_CODEC_HEVC_ENC |
                         VCN_CODEC_HEVC10_ENC;
    out->vcn1CodecMask = VCN_CODEC_H264_DEC | VCN_CODEC_HEVC_DEC |
                         VCN_CODEC_VP9_DEC | VCN_CODEC_H264_ENC |
                         VCN_CODEC_HEVC_ENC | VCN_CODEC_HEVC10_ENC;
    out->maxDecodeWidth = 7680u;
    out->maxDecodeHeight = 4320u;
    out->maxEncodeWidth = 7680u;
    out->maxEncodeHeight = 4320u;
    out->hasUnifiedQueue = true;
    out->hasLlqChannel = true;
    return true;
  }

  // Navi 22 (RX 6700 XT): VCN 3.0 dual-instance.
  if ((pciDeviceId & 0xFFF0u) == 0x73C0u || pciDeviceId == 0x73DFu) {
    out->ipGen = VCN_IP_VCN3;
    out->family = "Navi 22 (VCN 3.0)";
    out->numInstances = 2u;
    out->vcn0CodecMask = VCN_CODEC_H264_DEC | VCN_CODEC_HEVC_DEC |
                         VCN_CODEC_VP9_DEC | VCN_CODEC_AV1_DEC |
                         VCN_CODEC_JPEG_DEC | VCN_CODEC_LEGACY_DEC |
                         VCN_CODEC_H264_ENC | VCN_CODEC_HEVC_ENC |
                         VCN_CODEC_HEVC10_ENC;
    out->vcn1CodecMask = VCN_CODEC_H264_DEC | VCN_CODEC_HEVC_DEC |
                         VCN_CODEC_VP9_DEC | VCN_CODEC_H264_ENC |
                         VCN_CODEC_HEVC_ENC | VCN_CODEC_HEVC10_ENC;
    out->maxDecodeWidth = 7680u;
    out->maxDecodeHeight = 4320u;
    out->maxEncodeWidth = 7680u;
    out->maxEncodeHeight = 4320u;
    out->hasUnifiedQueue = true;
    out->hasLlqChannel = true;
    return true;
  }

  // Navi 23 (RX 6600 / 6600 XT / W6600): VCN 3.0 single-instance.
  if ((pciDeviceId & 0xFFF0u) == 0x73E0u || pciDeviceId == 0x73FFu) {
    out->ipGen = VCN_IP_VCN3;
    out->family = "Navi 23 (VCN 3.0)";
    out->numInstances = 1u;
    out->vcn0CodecMask = VCN_CODEC_H264_DEC | VCN_CODEC_HEVC_DEC |
                         VCN_CODEC_VP9_DEC | VCN_CODEC_AV1_DEC |
                         VCN_CODEC_JPEG_DEC | VCN_CODEC_LEGACY_DEC |
                         VCN_CODEC_H264_ENC | VCN_CODEC_HEVC_ENC |
                         VCN_CODEC_HEVC10_ENC;
    out->vcn1CodecMask = 0u;
    out->maxDecodeWidth = 7680u;
    out->maxDecodeHeight = 4320u;
    out->maxEncodeWidth = 7680u;
    out->maxEncodeHeight = 4320u;
    out->hasUnifiedQueue = true;
    out->hasLlqChannel = true;
    return true;
  }

  // Navi 10 / 14 (RX 5500 / 5600 / 5700): VCN 2.0 single-instance (no AV1).
  if ((pciDeviceId & 0xFFF0u) == 0x7310u || (pciDeviceId & 0xFFF0u) == 0x7340u) {
    out->ipGen = VCN_IP_VCN2;
    out->family = "Navi 10/14 (VCN 2.0)";
    out->numInstances = 1u;
    out->vcn0CodecMask = VCN_CODEC_H264_DEC | VCN_CODEC_HEVC_DEC |
                         VCN_CODEC_VP9_DEC | VCN_CODEC_JPEG_DEC |
                         VCN_CODEC_LEGACY_DEC | VCN_CODEC_H264_ENC |
                         VCN_CODEC_HEVC_ENC | VCN_CODEC_HEVC10_ENC;
    out->vcn1CodecMask = 0u;
    out->maxDecodeWidth = 4096u;
    out->maxDecodeHeight = 2304u;
    out->maxEncodeWidth = 4096u;
    out->maxEncodeHeight = 2304u;
    out->hasUnifiedQueue = false;
    out->hasLlqChannel = true;
    return true;
  }

  return false;
}

void vcn_sched_init(VcnScheduler* sched, const VcnDeviceCaps* caps) {
  if (!sched || !caps) return;
  memset(sched, 0, sizeof(*sched));
  sched->caps = *caps;
  // Defensive invariant: AV1 and legacy decode must NEVER appear on VCN1.
  sched->caps.vcn1CodecMask &= ~(VCN_CODEC_AV1_DEC | VCN_CODEC_LEGACY_DEC);
  if (sched->caps.numInstances > 2u) sched->caps.numInstances = 2u;
  sched->sleepGeneration = 1u;
}

static bool is_encode_codec(VcnCodecBit codec) {
  return codec == VCN_CODEC_H264_ENC || codec == VCN_CODEC_HEVC_ENC ||
         codec == VCN_CODEC_HEVC10_ENC;
}

bool vcn_sched_acquire(VcnScheduler* sched, VcnCodecBit codec, uint32_t width,
                       uint32_t height, bool lowLatency, VcnLease* outLease) {
  if (!sched || !outLease || width == 0 || height == 0) return false;

  bool enc = is_encode_codec(codec);
  uint32_t maxW = enc ? sched->caps.maxEncodeWidth : sched->caps.maxDecodeWidth;
  uint32_t maxH = enc ? sched->caps.maxEncodeHeight : sched->caps.maxDecodeHeight;
  if (width > maxW || height > maxH) return false;

  bool ok0 = (sched->caps.vcn0CodecMask & (uint32_t)codec) != 0;
  bool ok1 = sched->caps.numInstances > 1u &&
             (sched->caps.vcn1CodecMask & (uint32_t)codec) != 0;

  // Hard silicon safety rule: AV1 and legacy decode always run on VCN0 only.
  if (codec == VCN_CODEC_AV1_DEC || codec == VCN_CODEC_LEGACY_DEC) {
    ok1 = false;
  }

  if (!ok0 && !ok1) return false;

  uint32_t inst = 0u;
  if (ok0 && ok1) {
    inst = (sched->activeJobs[1] < sched->activeJobs[0]) ? 1u : 0u;
  } else {
    inst = ok0 ? 0u : 1u;
  }

  VcnChannelType ch;
  if (enc) {
    if (lowLatency && sched->caps.hasLlqChannel) {
      ch = VCN_CHAN_ENC_LLQ;
    } else if (sched->caps.hasUnifiedQueue) {
      ch = VCN_CHAN_UNIFIED;
    } else {
      ch = VCN_CHAN_ENC;
    }
  } else {
    ch = sched->caps.hasUnifiedQueue ? VCN_CHAN_UNIFIED : VCN_CHAN_DEC;
  }

  sched->activeJobs[inst]++;
  outLease->instance = inst;
  outLease->channel = ch;
  outLease->sleepGeneration = sched->sleepGeneration;
  return true;
}

void vcn_sched_release(VcnScheduler* sched, const VcnLease* lease) {
  if (!sched || !lease) return;
  if (lease->instance < 2u && sched->activeJobs[lease->instance] > 0u) {
    sched->activeJobs[lease->instance]--;
  }
}

void vcn_sched_notify_wake(VcnScheduler* sched) {
  if (!sched) return;
  sched->sleepGeneration++;
}

bool vcn_sched_lease_stale(const VcnScheduler* sched, const VcnLease* lease) {
  if (!sched || !lease) return true;
  return lease->sleepGeneration != sched->sleepGeneration;
}
