#!/bin/zsh
# widedec_gpu.sh - widedec on the GPU: HEVC wider than 4096, 8-bit and 10-bit, each picture compared with a CPU
# decode. USES THE GPU, so build.sh does not run it. By hand, from GPU/encode, after build.sh, as yourself:
#   zsh tests/widedec_gpu.sh                      makes the clips and their CPU hashes, checks them with macOS's
#                                                 software decoder and stops: nothing reaches the GPU
#   zsh tests/widedec_gpu.sh --gpu [FILE ...]     then decodes them on the GPU, and the first 48 pictures of each
#                                                 FILE (HEVC 4:2:0, up to 8192x4320)
#
#   zsh tests/widedec_gpu.sh --speed              after a --gpu run that passed: the speed alone, each clip ten
#                                                 times and no picture looked at
#
# RISK: it passes on an RX 6800 XT (26.7.4), the only card that has run it. If the video engine does not take a stream, the GPU can
# hang and the Mac may need a hard reset. Save your work and close what matters first.
#
# It installs nothing and changes no other app. The test process gets its own VTDecoderXPCService, only that one is
# patched, and it is restored and ends with the test. SIP's Debugging Restrictions must be off, as for the service: a
# copy of vcnencodefix signed with tests/llrc_debugger.entitlements can then be run as you instead of root.
# Order: a control without the patch (must be refused), one picture of 4104x2304, then 24 pictures of each size from
# 4104x2304 to 8192x4320. It stops at the first picture that differs, fails or takes more than 15 s, and at the first
# GPU restart in the kernel log. Needs an FFmpeg with libx265 (FFMPEG=path to use another one).
# The clips stay in build/widedec_gpu, which the next build.sh deletes with the rest of build/.
# Exit status: 0 everything equal; 1 setup; 2 the GPU part stopped.
emulate -L zsh
setopt no_unset pipe_fail
here=${0:A:h:h}
FFMPEG=${FFMPEG:-ffmpeg}
gpu=0 speed=0 files=()
while (( $# )); do
  case $1 in
    --gpu) gpu=1; shift ;;
    --speed) gpu=1 speed=1; shift ;;
    -*) print "usage: zsh tests/widedec_gpu.sh [--gpu [FILE ...] | --speed]"; exit 1 ;;
    *) files+=(${1:A}); shift ;;
  esac
done
(( EUID != 0 )) || { print "run it as yourself, not with sudo"; exit 1; }
test=$here/build/obj/widedec_gpu_test
[[ -x $here/build/vcnencodefix && -x $test ]] || { print "run build.sh first"; exit 1; }
[[ $($FFMPEG -hide_banner -encoders 2>/dev/null) == *libx265* ]] || { print "$FFMPEG has no libx265"; exit 1; }
d=$here/build/widedec_gpu
mkdir -p $d

fail() { print -r -- "$1"; exit $2; }
hashes() {  # clip out pixel-format
  $FFMPEG -v error -nostdin -i $1 -map 0:v:0 -fps_mode passthrough -pix_fmt $3 -f framemd5 - |
    awk -F', *' '!/^#/ { print $NF }' > $2 && [[ -s $2 ]]
}
make_clip() {  # name size pictures pixel-format; the hashes come last, so a clip with hashes is complete
  [[ -s $d/$1.md5 ]] && return 0
  $FFMPEG -v error -nostdin -y -f lavfi -i "testsrc2=size=${2}:rate=30,noise=alls=10:allf=t" -frames:v $3 -pix_fmt $4 \
    -c:v libx265 -preset veryfast -x265-params "log-level=error:keyint=12:bframes=3:ref=3:open-gop=0" -tag:v hvc1 \
    $d/$1.mp4 && hashes $d/$1.mp4 $d/$1.md5 $4
}

print "== clips (FFmpeg, on the CPU)"
make_clip small 1280x720 1 yuv420p || fail "cannot make the small clip" 1
steps=(one-8 one-10)
make_clip one-8 4104x2304 1 yuv420p && make_clip one-10 4104x2304 1 yuv420p10le || fail "cannot make a clip" 1
for size in 4104x2304 5120x2880 6144x3456 7680x4320 8192x4320; do
  print "  $size"
  make_clip $size-8 $size 24 yuv420p && make_clip $size-10 $size 24 yuv420p10le || fail "cannot make a clip" 1
  steps+=($size-8 $size-10)
done
n=0
for f in $files; do
  n=$((n + 1))
  probe=$($FFMPEG -hide_banner -i $f 2>&1 | grep -m1 'Video: hevc')
  case $probe in
    *yuv420p10le*) fmt=yuv420p10le ;;
    *yuv420p[\(,\ ]*) fmt=yuv420p ;;
    *) fail "$f is not HEVC 4:2:0" 1 ;;
  esac
  $FFMPEG -v error -nostdin -y -i $f -map 0:v:0 -c copy -frames:v 48 -tag:v hvc1 $d/file$n.mp4 &&
    hashes $d/file$n.mp4 $d/file$n.md5 $fmt || fail "cannot cut $f" 1
  print "  file$n: ${f:t}"
  steps+=(file$n)
done

print "== macOS's software decoder (what widedec replaces)"
(( speed )) || for s in $steps; do
  print "$s"
  $test --software $d/$s.mp4 $d/$s.md5 || fail "the check itself does not hold for $s" 1
done
(( gpu )) || { print "clips and hashes are right; nothing was sent to the GPU (--gpu does that)"; exit 0; }

if (( speed )); then steps=(${steps:#one-*}); fi
print "== GPU"
cp $here/build/vcnencodefix $d/vcnencodefix &&
  codesign -f -s - --entitlements $here/tests/llrc_debugger.entitlements -i com.droga.vcnencodefix $d/vcnencodefix 2>/dev/null ||
  fail "cannot sign the copy" 1
state=$($d/vcnencodefix status --widedec)
[[ $state == *"widedec available"* && $state == *"access  allowed"* ]] ||
  fail "widedec is not available here:"$'\n'"$(print -r -- $state | grep -E 'widedec|access')" 1
start=$(date '+%Y-%m-%d %H:%M:%S')
restarts() {
  sleep 1
  /usr/bin/log show --start "$start" --style compact --predicate 'process == "kernel" AND (eventMessage CONTAINS[c] "restart channel" OR eventMessage CONTAINS[c] "event timeout" OR eventMessage CONTAINS[c] "GPU Restart")' 2>/dev/null | awk 'NR > 1'
}
print "control: 4104x2304 without the patch, must be refused"
$test --hardware $d/one-8.mp4 $d/one-8.md5
rc=$?
if (( rc == 0 )); then print "  not refused: the installed service already has widedec on"
elif (( rc != 2 )); then fail "stopped: the control ended with $rc" 2; fi
extra=""
(( speed )) && extra="--speed 10"
for s in $steps; do
  print "$s"
  $test --hardware $d/$s.mp4 $d/$s.md5 --warm $d/small.mp4 --patcher $d/vcnencodefix ${=extra}
  rc=$?
  found=$(restarts)
  [[ -z $found ]] || fail "stopped: the kernel reported a GPU problem"$'\n'"$found" 2
  (( rc == 0 )) || fail "stopped at $s (exit $rc)" 2
done
(( speed )) && { print "speed only; the kernel reported no GPU restart"; exit 0; }
print "every picture is equal to the CPU decode and the kernel reported no GPU restart"
