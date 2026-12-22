#!/bin/zsh
# Builds and runs the host tests and Metal checks for the video prototypes.
# Run under the machine lock; the Metal checks open the GPU. No kext, no driver
# patch, no clock or EFI change.
set -euo pipefail
cd "${0:A:h}"
OUT=${VIDEOTOOLS_OUT:-/tmp/videotools-build}
mkdir -p "$OUT"

clang -O2 -Wall -Wextra -Ihdr10plus hdr10plus/hdr10plus.c hdr10plus/hdr10plus_sei.c \
    hdr10plus/test_gemelo.c -lm -o "$OUT/hdr10plus_test"
clang -O2 -Wall -Wextra -Ihdr10plus hdr10plus/hdr10plus_analyze.c \
    hdr10plus/hdr10plus.c hdr10plus/hdr10plus_sei.c -lm -o "$OUT/hdr10plus_analyze"
clang -O2 -fobjc-arc -Ihdr10plus -framework Foundation -framework Metal \
    hdr10plus/metal_check.m hdr10plus/hdr10plus.c hdr10plus/hdr10plus_sei.c -lm \
    -o "$OUT/hdr10plus_metal"

clang -O2 -Wall -Wextra -Idenoise denoise/mctf.c denoise/mctf_gemelo.c \
    denoise/test_gemelo.c -lm -o "$OUT/mctf_test"
clang -O2 -Wall -Wextra -Idenoise denoise/mctf_cli.c denoise/mctf.c \
    denoise/mctf_gemelo.c -lm -o "$OUT/mctf"
clang -O2 -fobjc-arc -Idenoise -framework Foundation -framework Metal \
    denoise/metal_check.m denoise/mctf.c denoise/mctf_gemelo.c -lm \
    -o "$OUT/mctf_metal"

clang -O2 -Wall -Wextra -Iflow flow/test_gemelo.c flow/oflow.c -lm -o "$OUT/flow_test"
clang -O2 -Wall -Wextra -Iflow flow/oflow_cli.c flow/oflow.c -lm -o "$OUT/oflow"
clang -O2 -Wall -Wextra -Iflow flow/interp_cli.c flow/oflow.c -lm -o "$OUT/oflow_interp"
clang -O2 -fobjc-arc -Iflow flow/flow_metal_check.m flow/oflow.c \
    -framework Foundation -framework Metal -framework CoreVideo -lm \
    -o "$OUT/flow_metal_check"
clang -O2 -fobjc-arc -Iflow flow/flowmetal_cli.m flow/flowmetal.m flow/oflow.c \
    -framework Foundation -framework Metal -framework CoreVideo -lm \
    -o "$OUT/flowmetal"
clang -O2 -fobjc-arc -Iflow flow/flowvideo.m flow/flowmetal.m flow/oflow.c \
    -framework Foundation -framework Metal -framework CoreVideo -framework AVFoundation \
    -framework CoreMedia -framework VideoToolbox -lm -o "$OUT/flowvideo"

clang -O2 -Wall -Wextra -Isched sched/vcn_sched.c sched/sched_test.c -o "$OUT/sched_test"

clang -O2 -fobjc-arc -Wall -Wextra -framework Foundation -framework Metal \
    -framework VideoToolbox -framework CoreVideo -framework CoreMedia \
    metalops/metalops.m -o "$OUT/metalops_test"

clang -O2 -fobjc-arc -framework Foundation -framework VideoToolbox \
    -framework CoreMedia -framework CoreVideo -framework Metal \
    probes/vtprobe.m -o "$OUT/vtprobe"

clang -O2 -Wall -Wextra -fobjc-arc -DVCNLAYERS_LIB \
    layers/layerjoin.c layers/movwrite.c layers/vcnlayers.m \
    -framework Foundation -framework AVFoundation -framework VideoToolbox \
    -framework CoreMedia -framework CoreVideo -framework CoreGraphics \
    -framework ImageIO -o "$OUT/vcnlayers"

print "== host tests"
"$OUT/hdr10plus_test"
"$OUT/mctf_test"
"$OUT/flow_test"
"$OUT/sched_test"

if [[ ${1:-} != --host-only ]]; then
    print "== GPU Metal checks"
    HDR10PLUS_METAL="$PWD/hdr10plus/maxrgb_hist.metal" "$OUT/hdr10plus_metal"
    MCTF_METAL="$PWD/denoise/mctf.metal" "$OUT/mctf_metal"
    OFLOW_METAL="$PWD/flow/oflow_kernels.metal" "$OUT/flow_metal_check"
    OFLOW_METAL="$PWD/flow/oflow_kernels.metal" "$OUT/flowmetal" bench 192 128 fast 1
    "$OUT/metalops_test"
    "$OUT/vtprobe"
    print "== VCN layer encode tests"
    layers/test_layers.sh "$OUT/vcnlayers"
fi
print "videotools: all pass"
