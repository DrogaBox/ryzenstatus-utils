#!/bin/zsh
# tool_rule.sh - what counts as our GPU command, on a made-up install: a plain file by its
# written-down SHA-256, a link in /usr/local/bin only through its destination in
# GPU_TOOL_DIR and that destination's hash. Two pull requests met here (#219 moved the real
# binaries to /Library/PrivilegedHelperTools and left a link; #220 counted a command only by
# the hash written down when it was installed), and one rule has to cover both layouts:
# nothing else is ours.
#
#   tests/tool_rule.sh      exit 0 when every case decides as expected
#
# Nothing is installed, nothing is signed and nothing outside a temporary folder is read:
# the commands are plain files written here, and the records folder is a made-up one
# (VCNVT_FAKE_RECORDS, as tests/loader_install.sh does).
emulate -L zsh
setopt no_unset
ROOT=${0:A:h:h}
source $ROOT/install/common.zsh
T=$(mktemp -d -t tool_rule) || exit 1
trap '/bin/rm -rf "$T"' EXIT
pass=0
fail=0
ok() { print -r -- "PASS $1"; pass=$((pass + 1)); }
no() { print -r -- "FAIL $1"; fail=$((fail + 1)) }

# the records folder is this test's own, and only because the test says so
VCNVT_FAKE_RECORDS=$T/records
RECORD_FAKE_OK=1
/bin/mkdir -m 700 $T/records $T/lib $T/bin $T/elsewhere || exit 1
GPU_TOOL_DIR=$T/lib
GPU_LINK_DIR=$T/bin

# a command of ours: here a plain file, since no signature is made in a test. The rule asks
# the hash first, so the identifier never decides a case below.
print -r -- "one" > $T/lib/gpucontrol
/bin/chmod 755 $T/lib/gpucontrol
gpu_tool_record gpucontrol $T/lib/gpucontrol || { print -r -- "FAIL cannot write the record"; exit 1 }

# 1. our plain file, in the root-only folder, with the recorded hash
gpu_tool_ours $T/lib/gpucontrol gpucontrol && ok "a plain file with the recorded hash is ours" ||
  no "a plain file with the recorded hash is not ours"

# 2. a link in /usr/local/bin to that binary, hash still the recorded one
/bin/ln -s $T/lib/gpucontrol $T/bin/gpucontrol
gpu_tool_ours $T/bin/gpucontrol gpucontrol && ok "a link to our binary, same hash, is ours" ||
  no "a link to our binary, same hash, is not ours"

# 3. the link again, but the binary changed: the hash is not the recorded one
print -r -- "two" > $T/lib/gpucontrol
gpu_tool_ours $T/bin/gpucontrol gpucontrol && no "a link to a binary whose hash differs is ours" ||
  ok "a link to a binary whose hash differs is not ours"
gpu_tool_ours $T/lib/gpucontrol gpucontrol && no "a plain file whose hash differs is ours" ||
  ok "a plain file whose hash differs is not ours"

# 4. a link to a binary of the same name somewhere else: not ours, whatever its hash
print -r -- "one" > $T/elsewhere/gpucontrol
/bin/ln -sf $T/elsewhere/gpucontrol $T/bin/gpusensors
gpu_tool_ours $T/bin/gpusensors gpusensors && no "a link outside the root-only folder is ours" ||
  ok "a link outside the root-only folder is not ours"

# 5. a plain file in /usr/local/bin with the recorded hash: ours too (a packager that copied
#    instead of linking), and the same file with other bytes: not ours
print -r -- "one" > $T/lib/gpucontrol
/bin/rm -f $T/bin/gpusensors
print -r -- "one" > $T/bin/gpusensors
gpu_tool_record gpusensors $T/bin/gpusensors || { print -r -- "FAIL cannot write the second record"; exit 1 }
gpu_tool_ours $T/bin/gpusensors gpusensors && ok "a plain file in /usr/local/bin with the recorded hash is ours" ||
  no "a plain file in /usr/local/bin with the recorded hash is not ours"
print -r -- "three" > $T/bin/gpusensors
gpu_tool_ours $T/bin/gpusensors gpusensors && no "a plain file in /usr/local/bin with another hash is ours" ||
  ok "a plain file in /usr/local/bin with another hash is not ours"

# 6. no record at all: a plain file is then known by its identifier, and these carry none, so
#    nothing is ours; a link with no recorded hash is not ours whatever it points at.
/bin/rm -f $T/records/installed-tool-gpucontrol.txt
gpu_tool_ours $T/lib/gpucontrol gpucontrol && no "a file with no record and no identifier is ours" ||
  ok "a file with no record and no identifier is not ours"
print -r -- "one" > $T/lib/gpucontrol
/bin/ln -sf $T/lib/gpucontrol $T/bin/gpucontrol
gpu_tool_ours $T/bin/gpucontrol gpucontrol && no "a link with no recorded hash is ours" ||
  ok "a link with no recorded hash is not ours"

print -r -- ""
print -r -- "$pass passed, $fail failed"
(( ! fail ))
