#!/bin/zsh
# kextcheck/build.sh - builds check_build, which tells whether VCNJpeg and VCNEncodeFloor would
# work with the AMD driver of a macOS build, and code_check_test, into kextcheck/build/. Needs
# the Command Line Tools only.
emulate -L zsh
setopt err_exit no_unset pipe_fail
HERE=${0:A:h}
ROOT=${HERE:h}
B=$HERE/build
mkdir -p $B
F=(-std=c++17 -arch x86_64 -Wall -Wextra -Werror -I$HERE -I$ROOT/jpeg/kext -I$ROOT/encode/kext)
xcrun clang++ $F -O2 $HERE/check_build.cpp -o $B/check_build
xcrun clang++ $F -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=undefined \
  $HERE/tests/code_check_test.cpp -o $B/code_check_test
print "built kextcheck/build/check_build and code_check_test"
