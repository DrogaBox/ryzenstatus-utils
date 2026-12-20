#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror gpu_fan_source_test.cpp -o "$OUT/gpu_fan_source_test"
"$OUT/gpu_fan_source_test"
