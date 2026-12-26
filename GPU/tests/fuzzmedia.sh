#!/bin/zsh
# fuzzmedia.sh - makes the small valid streams that decode/tests/parsefuzz damages,
# one for each parser: AV1, VP9, HEVC, MPEG-2, MPEG-4, VC-1 and JPEG.
#
#   zsh tests/fuzzmedia.sh OUTDIR
#
# Everything is encoded here in software by ffmpeg (libaom-av1 or libsvtav1,
# libvpx-vp9, libx265, mpeg2video, mpeg4, mjpeg); no hardware encoder, no
# network, no GPU. ffmpeg has no VC-1 encoder, so vc1.adv is a small hand-built
# Annex B advanced-profile sequence (sequence header, entry point, five frame
# headers and an end code) that legacyparse.c and vc1parse.c read.
#
# FFMPEG may name the ffmpeg to use; default /usr/local/bin/ffmpeg, else the
# one of PATH. Exit status 0 done, 2 ffmpeg or an encoder is missing.
emulate -L zsh
setopt err_exit no_unset pipe_fail

out=${1:-}
[[ -n $out ]] || { print -u2 "usage: zsh tests/fuzzmedia.sh OUTDIR"; exit 64; }
ff=${FFMPEG:-}
if [[ -z $ff ]]; then
  if [[ -x /usr/local/bin/ffmpeg ]]; then
    ff=/usr/local/bin/ffmpeg
  else
    ff=$(command -v ffmpeg 2>/dev/null) || { print -u2 "ffmpeg is not installed (set FFMPEG)"; exit 2; }
  fi
fi
[[ -x $ff ]] || { print -u2 "ffmpeg is not executable: $ff"; exit 2; }
encoders=$("$ff" -hide_banner -encoders 2>/dev/null) || { print -u2 "ffmpeg -encoders failed"; exit 2; }

mkdir -p "$out"
src=(-nostdin -hide_banner -loglevel error -y -f lavfi -i testsrc2=s=128x96:r=10)

if [[ $encoders == *libaom-av1* ]]; then
  "$ff" $src -frames:v 5 -c:v libaom-av1 -cpu-used 8 -crf 40 -b:v 0 -pix_fmt yuv420p -f ivf "$out/av1.ivf"
elif [[ $encoders == *libsvtav1* ]]; then
  "$ff" $src -frames:v 5 -c:v libsvtav1 -preset 12 -crf 40 -b:v 0 -pix_fmt yuv420p -f ivf "$out/av1.ivf"
else
  print -u2 "ffmpeg has neither libaom-av1 nor libsvtav1"; exit 2
fi
[[ $encoders == *libvpx-vp9* ]] || { print -u2 "ffmpeg has no libvpx-vp9"; exit 2; }
"$ff" $src -frames:v 5 -c:v libvpx-vp9 -b:v 100k -cpu-used 5 -pix_fmt yuv420p -f ivf "$out/vp9.ivf"
[[ $encoders == *libx265* ]] || { print -u2 "ffmpeg has no libx265"; exit 2; }
"$ff" $src -frames:v 5 -c:v libx265 -x265-params log-level=error -pix_fmt yuv420p -f hevc "$out/hevc.265"
[[ $encoders == *mpeg2video* ]] || { print -u2 "ffmpeg has no mpeg2video"; exit 2; }
"$ff" $src -frames:v 5 -c:v mpeg2video -q:v 5 -pix_fmt yuv420p -f mpeg2video "$out/mpeg2.m2v"
[[ $encoders == *mpeg4* ]] || { print -u2 "ffmpeg has no mpeg4"; exit 2; }
"$ff" $src -frames:v 5 -c:v mpeg4 -q:v 5 -pix_fmt yuv420p -f m4v "$out/mpeg4.m4v"
[[ $encoders == *mjpeg* ]] || { print -u2 "ffmpeg has no mjpeg"; exit 2; }
"$ff" $src -frames:v 1 -c:v mjpeg -q:v 5 -pix_fmt yuvj420p -f mjpeg "$out/mjpeg.jpg"

# VC-1 advanced profile: sequence header (0x0F), entry point (0x0E), five
# frame headers (0x0D) and an end-of-sequence code (0x0A).
print -r -- \
  '0000010fda002cf11f89100000000000000000040000010e088552ac4fc3bdb00000010dc04242420000010d004242420000010d804242420000010de04242420000010df04242420000010a' \
  | /usr/bin/xxd -r -p > "$out/vc1.adv"
