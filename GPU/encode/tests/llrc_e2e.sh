#!/bin/zsh
# llrc_e2e.sh - llrc end to end through macOS's own encoder services, without root. Uses the GPU, so build.sh
# does not run it. By hand, from GPU/encode, after build.sh, as yourself (not with sudo):
#   zsh tests/llrc_e2e.sh
#
# It needs SIP's Debugging Restrictions off (as the service does). Then a tool signed with the debugger entitlement
# can get the task of its own user's processes, macOS's encoder services included, so the real service can be run
# as you instead of root, on the test's own processes only:
#   1. copies build/vcnencodefix and build/obj/llrc_gpu_test into build/obj/llrc_e2e, signs the service and the
#      launcher with tests/llrc_debugger.entitlements, and two client copies with the identifiers
#      com.droga.llrc-test.optin and com.droga.llrc-test.other;
#   2. starts that vcnencodefix as "watch --llrc=com.droga.llrc-test.optin" with every other fix off, so it can
#      only write into the opted-in client and the encoder service started for it;
#   3. starts both clients at once, each its own responsible process (as apps started from the Dock are): the
#      opted-in one asks for low-latency H.264 with hardware required, as Chrome does; the other one opens a normal
#      session, as OBS does. Both encode 720p30 for 10 s with a bitrate step from 4 to 2 Mbit/s at 5 s;
#   4. at 3 s it maps each encoder service to its client (responsible process), reads both halves' bytes in all
#      four processes and runs `vcnencodefix status`; at the end it checks the encodes (llrc_gpu_test pair).
# Expected: one encoder service per client; the opted-in client and its service patched, the other client and its
# service untouched; the opted-in session follows the step within a second, the other one shows Apple's slow rate
# control. With hw.vcnhevc10 present the watch's start tries to set it and is refused (it is root-only): harmless.
# An installed vcnencodefix service keeps patching preset and hevc10 into both services, as it does for every app.
emulate -L zsh
setopt no_unset pipe_fail
here=${0:A:h:h}
(( EUID != 0 )) || { print "run it as yourself, not with sudo"; exit 1; }
[[ -x $here/build/vcnencodefix && -x $here/build/obj/llrc_gpu_test ]] || { print "run build.sh first"; exit 1; }
d=$here/build/obj/llrc_e2e
rm -rf $d && mkdir -p $d
ent=$here/tests/llrc_debugger.entitlements
cp $here/build/vcnencodefix $d/vcnencodefix
cp $here/build/obj/llrc_gpu_test $d/launcher
cp $here/build/obj/llrc_gpu_test $d/client-optin
cp $here/build/obj/llrc_gpu_test $d/client-other
codesign -f -s - --entitlements $ent -i com.droga.vcnencodefix $d/vcnencodefix 2>/dev/null
codesign -f -s - --entitlements $ent -i com.droga.llrc-test.launcher $d/launcher 2>/dev/null
codesign -f -s - -i com.droga.llrc-test.optin $d/client-optin 2>/dev/null
codesign -f -s - -i com.droga.llrc-test.other $d/client-other 2>/dev/null
id=com.droga.llrc-test.optin
$d/vcnencodefix watch --no-preset --no-wide --no-async --no-cc --no-hevc10 --llrc=$id > $d/watch.log 2>&1 &
watch=$!
sleep 1
$d/launcher pair $d/client-optin $d/client-other $id $d/vcnencodefix | grep -vE '^objc|AddInstanceForFactory|GVA encoder info'
rc=$?
kill $watch 2>/dev/null
wait $watch 2>/dev/null
print -- "-- watch log:"
cat $d/watch.log
exit $rc
