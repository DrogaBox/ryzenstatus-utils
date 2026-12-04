#!/bin/zsh
# run.sh - host tests of the DaVinci Resolve part: the Matroska/VP9 reader (built-in cases,
# then real files made with ffmpeg when it has libvpx-vp9) and the loadcmd tool on a small
# universal program. Needs no GPU and changes nothing outside a temporary folder.
#   resolve/tests/run.sh [FFMPEG]
emulate -L zsh
setopt err_exit no_unset pipe_fail
HERE=${0:A:h}
R=${HERE:h}
B=$R/build
$R/build.sh tests >/dev/null
T=$(mktemp -d -t vcnresolve-test)
trap '/bin/rm -rf "$T"' EXIT
fails=0
ok() { print -r -- "ok    $1"; }
bad() { print -r -- "FAIL  $1"; fails=$((fails + 1)); }

$B/mkv_test || fails=$((fails + 1))

FF=${1:-$(whence -p ffmpeg || true)}
if [[ -n $FF ]] && $FF -hide_banner -encoders 2>/dev/null | grep -q libvpx-vp9; then
  src=(-f lavfi -i testsrc2=size=320x240:rate=30 -t 1)
  vp9=(-c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 1M)
  $FF -hide_banner -loglevel error $src $vp9 -pix_fmt yuv420p $T/p0.webm
  $FF -hide_banner -loglevel error $src $vp9 -profile:v 2 -pix_fmt yuv420p10le $T/p2.webm
  $FF -hide_banner -loglevel error $src $vp9 -profile:v 1 -pix_fmt yuv444p $T/p1.mkv
  $FF -hide_banner -loglevel error $src $vp9 -pix_fmt yuv420p -live 1 -f webm $T/live.webm
  $FF -hide_banner -loglevel error -f lavfi -i testsrc2=size=640x360:rate=30 -t 1 $vp9 \
      -pix_fmt yuv420p10le -profile:v 2 $T/a.webm
  $FF -hide_banner -loglevel error -i $T/p0.webm -i $T/a.webm -map 0:v -map 1:v -c copy $T/two.mkv
  $FF -hide_banner -loglevel error $src -c:v libx264 $T/h264.mkv 2>/dev/null || \
    $FF -hide_banner -loglevel error $src -c:v mpeg4 $T/h264.mkv
  $FF -hide_banner -loglevel error -i $T/p0.webm -c copy $T/p0.mp4
  $B/mkv_test $T/p0.webm 1 320 240 0 8 1 1 || fails=$((fails + 1))
  $B/mkv_test $T/p2.webm 1 320 240 2 10 1 1 || fails=$((fails + 1))
  $B/mkv_test $T/p1.mkv 1 320 240 1 8 0 0 || fails=$((fails + 1))
  $B/mkv_test $T/live.webm 1 320 240 0 8 1 1 || fails=$((fails + 1))
  $B/mkv_test $T/two.mkv 2 320 240 0 8 1 1 640 360 2 10 1 1 || fails=$((fails + 1))
  $B/mkv_test $T/h264.mkv 0 || fails=$((fails + 1))
  $B/mkv_test $T/p0.mp4 0 || fails=$((fails + 1))
  head -c 100000 $T/p2.webm > $T/cut.webm  # tracks present, frames maybe cut
  $B/mkv_test $T/cut.webm 1 || fails=$((fails + 1))
  head -c 300 $T/p2.webm > $T/tiny.webm
  $B/mkv_test $T/tiny.webm 0 || fails=$((fails + 1))
else
  print -r -- "skip  files: no ffmpeg with libvpx-vp9 (pass its path as the argument)"
fi

# loadcmd on a universal program (x86_64 + arm64)
print 'int main(void){return 7;}' > $T/p.c
xcrun clang -arch x86_64 -arch arm64 -Wl,-headerpad,0x1000 $T/p.c -o $T/prog
xcrun clang -arch x86_64 $T/p.c -o $T/nopad  # the default header room is too small
cp $T/prog $T/orig
L=$B/loadcmd
D="/Library/Application Support/RyzenStatus GPU/Resolve/vcnresolve.dylib"
$L check $T/prog $D && bad "check before add" || ok "check before add: absent"
$L add $T/prog $D && ok "add" || bad "add"
$L check $T/prog $D && ok "check after add" || bad "check after add"
n=$(otool -arch x86_64 -l $T/prog | grep -c "name $D" || true)
[[ $n == 1 ]] && ok "otool sees one command in x86_64" || bad "otool x86_64: $n"
n=$(otool -arch arm64 -l $T/prog | grep -c "name $D" || true)
[[ $n == 0 ]] && ok "arm64 part untouched" || bad "arm64: $n"
$L add $T/prog $D && n=$(otool -arch x86_64 -l $T/prog | grep -c "name $D" || true)
[[ $n == 1 ]] && ok "second add changes nothing" || bad "second add: $n"
codesign -f -s - $T/prog 2>/dev/null
rc=0; arch -x86_64 $T/prog || rc=$?
[[ $rc == 7 ]] && ok "signed again, runs with the weak library missing" || bad "run: $rc"
$L remove $T/prog $D && ok "remove" || bad "remove"
$L check $T/prog $D && bad "check after remove" || ok "check after remove: absent"
lc() { otool -arch x86_64 -l $1 | awk '$1 == "cmd" {print $2}'; }
cp $T/orig $T/signed; codesign -f -s - $T/signed 2>/dev/null  # signing adds LC_CODE_SIGNATURE to x86_64
[[ "$(lc $T/prog)" == "$(lc $T/signed)" ]] && ok "after remove: the same load commands as before" || bad "remove left other commands"
cp $T/orig $T/plain
$L add $T/plain $D && $L remove $T/plain $D
cmp -s $T/plain $T/orig && ok "add then remove without signing: same bytes" || bad "add then remove changed bytes"
$L add $T/prog relative/path 2>/dev/null && bad "relative path accepted" || ok "relative path refused"
print 'not mach-o' > $T/text
$L add $T/text $D 2>/dev/null && bad "text file accepted" || ok "text file refused"
$L add $T/nopad $D 2>/dev/null && bad "add without room accepted" || ok "no room after the commands: refused"
xcrun clang -arch arm64 $T/p.c -o $T/arm
$L add $T/arm $D 2>/dev/null && bad "arm64-only accepted" || ok "arm64-only file refused"

$HERE/install.sh || fails=$((fails + 1))
(( fails )) && { print -r -- "resolve tests: $fails failed"; exit 1; }
print -r -- "resolve tests: all passed"
