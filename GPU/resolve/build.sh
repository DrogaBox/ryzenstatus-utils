#!/bin/zsh
# build.sh - builds the DaVinci Resolve part (see resolve/README.md) into resolve/build/. It
# installs nothing.
#
#   resolve/build.sh          vcnresolve.dylib and the loadcmd tool
#   resolve/build.sh tests    also the host tests (resolve/tests/run.sh runs them)
#
# Needs only the Command Line Tools.
emulate -L zsh
setopt err_exit no_unset pipe_fail
HERE=${0:A:h}
VERSION=$(<$HERE/VERSION)
B=$HERE/build
mkdir -p $B
CF=(-arch x86_64 -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror)
# The path install/resolve.sh puts the library at; Resolve's executable names it.
xcrun clang $CF -dynamiclib -DVCNRESOLVE_VERSION="\"$VERSION\"" \
  -install_name "/Library/Application Support/RyzenStatus GPU/Resolve/vcnresolve.dylib" \
  -current_version $VERSION -compatibility_version 1.0.0 \
  $HERE/vcnresolve.c $HERE/mkvvp9.c -o $B/vcnresolve.dylib
xcrun clang $CF $HERE/loadcmd.c -o $B/loadcmd
xcrun clang $CF $HERE/resolveprobe.c -o $B/resolveprobe
codesign -f -s - $B/vcnresolve.dylib $B/loadcmd $B/resolveprobe 2>/dev/null
if [[ ${1:-} == tests ]]; then
  TF=(-arch x86_64 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined
      -fno-sanitize-recover=undefined -I$HERE)
  xcrun clang $TF $HERE/tests/mkv_test.c $HERE/mkvvp9.c -o $B/mkv_test
fi
print "resolve: built $VERSION in $B"

# What install/resolve.sh takes from this folder, with its SHA-256 (tools/sums.sh): as root,
# it runs and installs these from a checked copy of the folder only (stage_build in
# install/common.zsh).
zsh ${HERE:h}/tools/sums.sh $B resolve
