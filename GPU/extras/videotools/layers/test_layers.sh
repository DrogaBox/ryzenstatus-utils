#!/bin/zsh
# Small PNG-sequence tests for the HEVC alpha and MV-HEVC stereo CLI.
# Run under the machine lock: the encoder opens the GPU. No kext or EFI change.
set -euo pipefail
cd "${0:A:h}"
BIN=${1:-${VIDEOTOOLS_OUT:-/tmp/videotools-build}/vcnlayers}
[[ -x $BIN ]] || { print "test_layers: missing $BIN"; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { print "test_layers: FAIL: $*"; exit 1; }
have_ffmpeg=0
if command -v ffmpeg >/dev/null 2>&1; then have_ffmpeg=1; fi
md5raw() { md5 -q; }

# HEVC with alpha: colour + luma-only alpha, grouped hvcC, muxa brand.
"$BIN" alpha testdata/alpha "$TMP/alpha.mov" --fps=12 --bitrate=600000 \
    --keyint=4 --keep="$TMP/alpha_work" >"$TMP/alpha.log"
[[ -s "$TMP/alpha.mov" ]] || fail "alpha MOV not written"
[[ -s "$TMP/alpha_work/color.hevc" && -s "$TMP/alpha_work/alpha.hevc" ]] || fail "alpha streams missing"
for tag in muxa hvc1 hvcC; do
    LC_ALL=C grep -aq "$tag" "$TMP/alpha.mov" || fail "alpha MOV lacks $tag"
done
# Joining the kept streams again must work and produce the same file.
"$BIN" join-alpha "$TMP/alpha_work/color.hevc" "$TMP/alpha_work/alpha.hevc" \
    "$TMP/alpha_join.mov" --fps=12 >/dev/null
[[ -s "$TMP/alpha_join.mov" ]] || fail "join-alpha MOV not written"
if (( have_ffmpeg )); then
    base_sep=$(ffmpeg -v error -f hevc -i "$TMP/alpha_work/color.hevc" \
        -pix_fmt yuv420p -f rawvideo - | md5raw)
    base_mov=$(ffmpeg -v error -i "$TMP/alpha.mov" -pix_fmt yuv420p \
        -f rawvideo - | md5raw)
    [[ $base_sep == "$base_mov" ]] || fail "alpha base layer differs from separate decode"
    alpha_sep=$(ffmpeg -v error -f hevc -i "$TMP/alpha_work/alpha.hevc" \
        -vf extractplanes=y -pix_fmt gray -f rawvideo - | md5raw)
    alpha_mov=$(ffmpeg -v error -i "$TMP/alpha.mov" -vf alphaextract \
        -pix_fmt gray -f rawvideo - | md5raw)
    [[ $alpha_sep == "$alpha_mov" ]] || fail "alpha layer differs from separate decode"
    "$BIN" split "$TMP/alpha_work/joined.hevc" "$TMP/alpha_l0.hevc" "$TMP/alpha_l1.hevc" >/dev/null
    l0=$(ffmpeg -v error -f hevc -i "$TMP/alpha_l0.hevc" -pix_fmt yuv420p -f rawvideo - | md5raw)
    l1=$(ffmpeg -v error -f hevc -i "$TMP/alpha_l1.hevc" -pix_fmt yuv420p -f rawvideo - | md5raw)
    alpha_sep_yuv=$(ffmpeg -v error -f hevc -i "$TMP/alpha_work/alpha.hevc" \
        -pix_fmt yuv420p -f rawvideo - | md5raw)
    [[ $l0 == "$base_sep" && $l1 == "$alpha_sep_yuv" ]] || fail "split alpha layers differ"
    # A video with alpha as input (AVFoundation reader path).
    "$BIN" alpha "$TMP/alpha.mov" "$TMP/alpha_video.mov" --fps=12 \
        --bitrate=600000 --keyint=4 >/dev/null
    [[ -s "$TMP/alpha_video.mov" ]] || fail "alpha video input MOV not written"
fi

# MV-HEVC stereo (simulcast): two eye layers, lhvC + vexu + hfov boxes.
"$BIN" stereo testdata/left testdata/right "$TMP/stereo.mov" --fps=12 \
    --bitrate=600000 --keyint=4 --keep="$TMP/stereo_work" >"$TMP/stereo.log"
[[ -s "$TMP/stereo.mov" ]] || fail "stereo MOV not written"
[[ -s "$TMP/stereo_work/left.hevc" && -s "$TMP/stereo_work/right.hevc" ]] || fail "stereo streams missing"
for tag in hvc1 lhvC vexu hfov; do
    LC_ALL=C grep -aq "$tag" "$TMP/stereo.mov" || fail "stereo MOV lacks $tag"
done
"$BIN" join-stereo "$TMP/stereo_work/left.hevc" "$TMP/stereo_work/right.hevc" \
    "$TMP/stereo_join.mov" --fps=12 >/dev/null
[[ -s "$TMP/stereo_join.mov" ]] || fail "join-stereo MOV not written"
if (( have_ffmpeg )); then
    left_sep=$(ffmpeg -v error -f hevc -i "$TMP/stereo_work/left.hevc" \
        -pix_fmt yuv420p -f rawvideo - | md5raw)
    right_sep=$(ffmpeg -v error -f hevc -i "$TMP/stereo_work/right.hevc" \
        -pix_fmt yuv420p -f rawvideo - | md5raw)
    mov_left=$(ffmpeg -v error -i "$TMP/stereo.mov" -pix_fmt yuv420p \
        -f rawvideo - | md5raw)
    [[ $left_sep == "$mov_left" ]] || fail "stereo base view differs from separate decode"
    "$BIN" split "$TMP/stereo_work/joined.hevc" "$TMP/stereo_l.hevc" "$TMP/stereo_r.hevc" >/dev/null
    l=$(ffmpeg -v error -f hevc -i "$TMP/stereo_l.hevc" -pix_fmt yuv420p -f rawvideo - | md5raw)
    r=$(ffmpeg -v error -f hevc -i "$TMP/stereo_r.hevc" -pix_fmt yuv420p -f rawvideo - | md5raw)
    [[ $l == "$left_sep" && $r == "$right_sep" ]] || fail "split stereo views differ"
    # Two eye videos as input (AVFoundation reader path).
    "$BIN" stereo "$TMP/alpha.mov" "$TMP/alpha.mov" "$TMP/stereo_video.mov" \
        --fps=12 --bitrate=600000 --keyint=4 >/dev/null
    [[ -s "$TMP/stereo_video.mov" ]] || fail "stereo video input MOV not written"
fi
print "layers: all pass"
