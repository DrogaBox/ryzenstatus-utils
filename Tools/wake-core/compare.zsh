#!/bin/zsh
# Compares the CPU kext's two ways to choose the core a waking thread goes to, on the same boot:
#   debug.amd_wake_core 0   the core the thread last ran on (default since 3.47)
#   debug.amd_wake_core 1   the core that left idle last (until 3.46)
#
#   sudo zsh Tools/wake-core/compare.zsh [results.txt]
#
# Runs new, old, old, new, so that slow drift hits both alike: about a minute per side, two in all.
# Leave the Mac alone meanwhile, with music and other apps closed. In each run: a normal thread that
# sleeps 1 ms at a time, a real-time thread like audio (by timer, quiet and with half the CPUs busy,
# and woken by another thread), a C++ build on every CPU, and package power at rest.
# The sysctl goes back to the value it had, also with Ctrl-C. Nothing else on the Mac changes.
set -u
zmodload zsh/datetime
SYSCTL="${SYSCTL:-/usr/sbin/sysctl}"
KEY=debug.amd_wake_core
HERE="${0:A:h}"
OUT="${1:-}"
U="${SUDO_USER:?run with sudo}"
OLD="$($SYSCTL -n $KEY 2>/dev/null)" || { print -u2 "$KEY not found: kext 3.47 is not loaded, or -amdnoidle is set"; exit 1; }
[[ "$OLD" == [01] ]] || { print -u2 "$KEY has an unexpected value: $OLD"; exit 1; }
xcrun -f clang++ >/dev/null 2>&1 || { print -u2 "clang not found (xcode-select --install)"; exit 1; }
CPUS="$(/usr/sbin/sysctl -n hw.logicalcpu)"
as_user() { if [[ $EUID == 0 ]]; then sudo -u "$U" "$@"; else "$@"; fi }
WORK="$(as_user mktemp -d "${TMPDIR:-/tmp}/wake-core.XXXXXX")" || exit 1
finish() { $SYSCTL -w $KEY=$OLD >/dev/null; [[ "$WORK" == */wake-core.* ]] && as_user rm -r "$WORK"; }
trap finish EXIT
trap 'exit 130' INT TERM HUP

as_user xcrun clang -O2 "$HERE/measure.c" -framework IOKit -framework CoreFoundation -o "$WORK/measure" || exit 1
for i in {1..$(( CPUS * 2 ))}; do
  print -r -- "#include <regex>
#include <map>
#include <string>
#include <iostream>
int unit$i(const std::string &s) {
  std::map<std::string, int> m; std::regex r(\"([a-z]+)=([0-9]+)\");
  for (std::sregex_iterator i(s.begin(), s.end(), r), e; i != e; ++i) m[(*i)[1]] += std::stoi((*i)[2]);
  for (auto &p : m) std::cout << p.first << p.second; return (int)m.size() + $i; }" | as_user tee "$WORK/unit$i.cpp" >/dev/null
done
build() {
  local t0=$EPOCHREALTIME
  as_user zsh -c 'cd "$1" && print -l unit*.cpp | xargs -P "$2" -I{} xcrun clang++ -std=c++17 -O2 -c {} -o {}.o' - "$WORK" "$CPUS" || return 1
  printf 'build_seconds %.2f\n' $(( EPOCHREALTIME - t0 ))
}
side() {
  $SYSCTL -w $KEY=$1 >/dev/null || return 1
  local got="$($SYSCTL -n $KEY)"
  [[ "$got" == "$1" ]] || { print -u2 "$KEY did not take $1"; return 1; }
  sleep 1
  print "way $1 normal $(as_user "$WORK/measure" same 2000)"
  print "way $1 audio_quiet $(as_user "$WORK/measure" timer 4 0)"
  print "way $1 audio_loaded $(as_user "$WORK/measure" timer 4 $(( CPUS / 2 )))"
  print "way $1 audio_signal $(as_user "$WORK/measure" signal 3 0)"
  print "way $1 build $(build)"
  sleep 3
  print "way $1 rest $(as_user "$WORK/measure" watts 10)"
}
build >/dev/null || { print -u2 "the test build failed"; exit 1; }     # warms the disk cache
for way in 0 1 1 0; do side $way | as_user tee -a "$WORK/raw"; done
as_user python3 -I - "$WORK/raw" <<'P' | as_user tee "$WORK/table"
import sys
d = {}
for line in open(sys.argv[1]):
    f = line.split()
    if len(f) < 5 or f[0] != "way":
        continue
    for name, value in zip(f[3::2], f[4::2]):
        d.setdefault((f[2], name), {}).setdefault(f[1], []).append(float(value))
print(f"\n{'':36}{'own core (new)':>16}{'last awake (old)':>18}{'change':>9}")
for (part, name), v in d.items():
    if not v.get("0") or not v.get("1"):
        continue
    # The worst wake is kept as the worst of both runs; the rest are averages.
    pick = max if name.endswith("_max") or name.startswith("late") else lambda x: sum(x) / len(x)
    new, old = pick(v["0"]), pick(v["1"])
    change = f"{100 * (new - old) / old:+.1f}%" if old else ""
    print(f"{part + ' ' + name:36}{new:16.1f}{old:18.1f}{change:>9}")
P
if [[ -n "$OUT" ]]; then as_user zsh -c 'cat "$1/raw" "$1/table" > "$2"' - "$WORK" "$OUT" && print "Saved in $OUT"; fi
