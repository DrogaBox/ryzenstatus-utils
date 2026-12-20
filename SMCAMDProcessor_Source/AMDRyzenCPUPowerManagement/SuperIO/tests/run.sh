#!/bin/zsh
# Builds the pure C++ NCT67XX chip/register/pin model in user space and runs
# the table tests (no IOKit, no kernel headers, no hardware access).
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
    nct_model_test.cpp -o "$OUT/nct_model_test"
"$OUT/nct_model_test"
