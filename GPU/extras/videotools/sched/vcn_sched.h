// Cleanroom VCN0/VCN1 hardware instance & capability scheduler.
//
// Enforces VCN hardware invariants (notably: AV1 and legacy decode are always
// pinned to VCN0, matching AMD VCN 3.0 silicon and Linux vcn_v3_0_dec_msg).

#ifndef VCNIOKIT_VCN_SCHED_H_
#define VCNIOKIT_VCN_SCHED_H_

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
  VCN_IP_UNKNOWN = 0,
  VCN_IP_UVD7 = 1,   // Vega 10 / 20
  VCN_IP_VCN2 = 2,   // Navi 10 / 14
  VCN_IP_VCN3 = 3,   // Navi 21 / 22 / 23
} VcnIpGen;

typedef enum {
  VCN_CODEC_H264_DEC = 1u << 0,
  VCN_CODEC_HEVC_DEC = 1u << 1,
  VCN_CODEC_VP9_DEC = 1u << 2,
  VCN_CODEC_AV1_DEC = 1u << 3,
  VCN_CODEC_JPEG_DEC = 1u << 4,
  VCN_CODEC_LEGACY_DEC = 1u << 5,  // MPEG-2 / VC-1 / MPEG-4
  VCN_CODEC_H264_ENC = 1u << 8,
  VCN_CODEC_HEVC_ENC = 1u << 9,
  VCN_CODEC_HEVC10_ENC = 1u << 10,
} VcnCodecBit;

typedef enum {
  VCN_CHAN_UNIFIED = 0,
  VCN_CHAN_DEC = 1,
  VCN_CHAN_ENC = 2,
  VCN_CHAN_ENC_LLQ = 3,  // Low-latency rate control encode ring
} VcnChannelType;

typedef struct {
  VcnIpGen ipGen;
  const char* family;
  uint32_t numInstances;       // 1 or 2 (VCN0, optional VCN1)
  uint32_t vcn0CodecMask;      // codecs supported on VCN0
  uint32_t vcn1CodecMask;      // codecs supported on VCN1 (never includes AV1!)
  uint32_t maxDecodeWidth;
  uint32_t maxDecodeHeight;
  uint32_t maxEncodeWidth;
  uint32_t maxEncodeHeight;
  bool hasUnifiedQueue;
  bool hasLlqChannel;
} VcnDeviceCaps;

typedef struct {
  VcnDeviceCaps caps;
  uint32_t activeJobs[2];      // active job count per instance (0=VCN0, 1=VCN1)
  uint64_t sleepGeneration;    // incremented on every system wake
} VcnScheduler;

typedef struct {
  uint32_t instance;           // 0 = VCN0, 1 = VCN1
  VcnChannelType channel;
  uint64_t sleepGeneration;
} VcnLease;

bool vcn_device_caps_for_pci(uint32_t pciDeviceId, VcnDeviceCaps* out);
void vcn_sched_init(VcnScheduler* sched, const VcnDeviceCaps* caps);

// Acquires an instance + channel for a codec workload.
// Guarantees AV1 and legacy decode NEVER run on VCN1.
bool vcn_sched_acquire(VcnScheduler* sched, VcnCodecBit codec, uint32_t width,
                       uint32_t height, bool lowLatency, VcnLease* outLease);
void vcn_sched_release(VcnScheduler* sched, const VcnLease* lease);

// Sleep/wake tracking: sessions whose sleepGeneration lags must re-init / IDR.
void vcn_sched_notify_wake(VcnScheduler* sched);
bool vcn_sched_lease_stale(const VcnScheduler* sched, const VcnLease* lease);

#ifdef __cplusplus
}
#endif

#endif  // VCNIOKIT_VCN_SCHED_H_
