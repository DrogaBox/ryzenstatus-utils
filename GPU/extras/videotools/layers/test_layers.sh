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

clang -O2 -Wall -Wextra -fobjc-arc check_layers.m -framework Foundation \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -framework CoreGraphics -framework ImageIO -o "$TMP/check_layers"

# HEVC with alpha: colour + luma-only alpha, grouped hvcC, muxa brand.
"$BIN" alpha testdata/alpha "$TMP/alpha.mov" --fps=12 --bitrate=600000 \
    --keyint=4 --keep="$TMP/alpha_work" >"$TMP/alpha.log"
[[ -s "$TMP/alpha.mov" ]] || fail "alpha MOV not written"
[[ -s "$TMP/alpha_work/color.hevc" && -s "$TMP/alpha_work/alpha.hevc" ]] || fail "alpha streams missing"
for tag in muxa hvc1 hvcC colr; do
    LC_ALL=C grep -aq "$tag" "$TMP/alpha.mov" || fail "alpha MOV lacks $tag"
done
"$TMP/check_layers" alpha "$TMP/alpha.mov" testdata/alpha || fail "alpha MOV does not follow the alpha profile"
# Joining the kept streams again must work and produce the same file.
"$BIN" join-alpha "$TMP/alpha_work/color.hevc" "$TMP/alpha_work/alpha.hevc" \
    "$TMP/alpha_join.mov" --fps=12 >/dev/null
cmp -s "$TMP/alpha.mov" "$TMP/alpha_join.mov" || fail "join-alpha MOV differs"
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
    # The profile wants every chroma sample of the alpha layer to be 128.
    for plane in u v; do
        other=$(ffmpeg -v error -f hevc -i "$TMP/alpha_l1.hevc" -vf "extractplanes=$plane" \
            -f rawvideo - | LC_ALL=C tr -d '\200' | wc -c)
        (( other == 0 )) || fail "alpha layer $plane plane is not all 128"
    done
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
for tag in hvc1 lhvC colr vexu proj hfov; do
    LC_ALL=C grep -aq "$tag" "$TMP/stereo.mov" || fail "stereo MOV lacks $tag"
done
"$TMP/check_layers" stereo "$TMP/stereo.mov" || fail "stereo MOV does not read as stereo MV-HEVC"
"$BIN" join-stereo "$TMP/stereo_work/left.hevc" "$TMP/stereo_work/right.hevc" \
    "$TMP/stereo_join.mov" --fps=12 >/dev/null
[[ -s "$TMP/stereo_join.mov" ]] || fail "join-stereo MOV not written"
"$TMP/check_layers" stereo "$TMP/stereo_join.mov" || fail "join-stereo MOV does not read as stereo MV-HEVC"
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
    # The same layers with a declared dependency (short SPS form).
    clang -O2 -Wall -Wextra layerjoin.c -o "$TMP/layerjoin"
    clang -O2 -Wall -Wextra movwrite.c -o "$TMP/movwrite"
    "$TMP/layerjoin" simulcast "$TMP/stereo_work/left.hevc" \
        "$TMP/stereo_work/right.hevc" "$TMP/dep.hevc" --dep >/dev/null
    "$TMP/movwrite" stereo "$TMP/dep.hevc" "$TMP/dep.mov" --fps=12 >/dev/null
    "$TMP/check_layers" stereo "$TMP/dep.mov" || fail "dependent-layer MOV does not read as stereo MV-HEVC"
    "$TMP/layerjoin" split "$TMP/dep.hevc" "$TMP/dep_l.hevc" "$TMP/dep_r.hevc" >/dev/null
    dl=$(ffmpeg -v error -f hevc -i "$TMP/dep_l.hevc" -pix_fmt yuv420p -f rawvideo - | md5raw)
    dr=$(ffmpeg -v error -f hevc -i "$TMP/dep_r.hevc" -pix_fmt yuv420p -f rawvideo - | md5raw)
    [[ $dl == "$left_sep" && $dr == "$right_sep" ]] || fail "split dependent-layer views differ"
    # A multiview decoder must get both eyes out of the MOV itself.
    if ffmpeg -hide_banner -h decoder=hevc 2>/dev/null | grep view_ids >/dev/null; then
        for mov in stereo dep; do
            vr=$(ffmpeg -v error -i "$TMP/$mov.mov" -map 0:v:view:1 \
                -pix_fmt yuv420p -f rawvideo - | md5raw)
            [[ $vr == "$right_sep" ]] || fail "$mov MOV: right eye differs from separate decode"
        done
    fi
    # Two eye videos as input (AVFoundation reader path).
    "$BIN" stereo "$TMP/alpha.mov" "$TMP/alpha.mov" "$TMP/stereo_video.mov" \
        --fps=12 --bitrate=600000 --keyint=4 >/dev/null
    [[ -s "$TMP/stereo_video.mov" ]] || fail "stereo video input MOV not written"
fi
print "layers: all pass"
