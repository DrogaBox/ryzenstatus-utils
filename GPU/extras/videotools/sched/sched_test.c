#include "vcn_sched.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    VcnDeviceCaps caps;
    assert(vcn_device_caps_for_pci(0x73BFu, &caps));
    assert(caps.numInstances == 2u);
    assert(vcn_device_caps_for_pci(0x73FFu, &caps)); /* Navi 23 single */
    assert(caps.numInstances == 1u);
    assert(vcn_device_caps_for_pci(0x73BFu, &caps));
    caps.vcn1CodecMask |= VCN_CODEC_AV1_DEC | VCN_CODEC_LEGACY_DEC;
    VcnScheduler s;
    vcn_sched_init(&s, &caps);
    assert((s.caps.vcn1CodecMask & (VCN_CODEC_AV1_DEC | VCN_CODEC_LEGACY_DEC)) == 0);
    VcnLease l1, l2, l3, l4;
    assert(vcn_sched_acquire(&s, VCN_CODEC_AV1_DEC, 3840, 2160, false, &l1));
    assert(l1.instance == 0u);
    assert(vcn_sched_acquire(&s, VCN_CODEC_AV1_DEC, 1920, 1080, false, &l2));
    assert(l2.instance == 0u);
    assert(vcn_sched_acquire(&s, VCN_CODEC_VP9_DEC, 3840, 2160, false, &l3));
    assert(l3.instance == 1u);
    assert(vcn_sched_acquire(&s, VCN_CODEC_HEVC10_ENC, 3840, 2160, true, &l4));
    assert(l4.channel == VCN_CHAN_ENC_LLQ);
    assert(!vcn_sched_lease_stale(&s, &l4));
    vcn_sched_notify_wake(&s);
    assert(vcn_sched_lease_stale(&s, &l4));
    vcn_sched_release(&s, &l1); vcn_sched_release(&s, &l2);
    vcn_sched_release(&s, &l3); vcn_sched_release(&s, &l4);
    assert(s.activeJobs[0] == 0 && s.activeJobs[1] == 0);
    /* Navi 23: AV1 and VP9 both on VCN0, VP9 cannot spill to VCN1 */
    assert(vcn_device_caps_for_pci(0x73FFu, &caps));
    vcn_sched_init(&s, &caps);
    assert(vcn_sched_acquire(&s, VCN_CODEC_AV1_DEC, 1920, 1080, false, &l1));
    assert(vcn_sched_acquire(&s, VCN_CODEC_VP9_DEC, 1920, 1080, false, &l2));
    assert(l1.instance == 0 && l2.instance == 0);
    vcn_sched_release(&s, &l1); vcn_sched_release(&s, &l2);
    printf("sched: all pass\n");
    return 0;
}
