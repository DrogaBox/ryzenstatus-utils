#!/bin/zsh
# Compares AMDCCDScheduler 0.4.0 as it comes, which places threads like 0.3.1, with its two optional
# rules switched on, same boot:
#   debug.ccd_rank   start threads on the best core by the firmware's ranking
#   debug.ccd_rest   ms of rest after which a process may leave a busy CCD
# Both are off by default. The script switches them on for its runs and leaves them as it found them,
# also after Ctrl-C.
#
#   sudo zsh Tools/ccd/switches.zsh [results.txt]
#
# Runs off, on, on, off, so that slow drift hits both alike: about four minutes. Leave the Mac alone
# meanwhile, with music and other apps closed: a single thread only gets the better CCD while nothing
# else runs there. In each run: one thread at work (single.c), the Node worker pool with 4 and 8 workers
# when node is installed, and package power at rest. "moved" says how often the rules moved a process
# in that run; with none, the times on both sides compare the same thing.
# ON="1 0" or ON="0 1000" tries one rule alone.
set -u
SYSCTL="${SYSCTL:-/usr/sbin/sysctl}"
HERE="${0:A:h}"
OUT="${1:-}"
OFF="0 0"
ON="${ON:-1 1000}"
U="${SUDO_USER:?run with sudo}"
as_user() { if [[ $EUID == 0 ]]; then sudo -u "$U" "$@"; else "$@"; fi }
NODE="${NODE:-$(as_user zsh -lc 'command -v node' 2>/dev/null)}"
RANK="$($SYSCTL -n debug.ccd_rank 2>/dev/null)" && REST="$($SYSCTL -n debug.ccd_rest 2>/dev/null)" ||
  { print -u2 "debug.ccd_rank not found: AMDCCDScheduler 0.4.0 is not loaded"; exit 1; }
xcrun -f clang >/dev/null 2>&1 || { print -u2 "clang not found (xcode-select --install)"; exit 1; }
WORK="$(as_user mktemp -d "${TMPDIR:-/tmp}/ccd-switches.XXXXXX")" || exit 1
set_to() {
  $SYSCTL -w debug.ccd_rank=$1 debug.ccd_rest=$2 >/dev/null 2>&1
  [[ "$($SYSCTL -n debug.ccd_rank) $($SYSCTL -n debug.ccd_rest)" == "$1 $2" ]]
}
finish() { set_to $RANK $REST; [[ "$WORK" == */ccd-switches.* ]] && as_user rm -r "$WORK"; }
trap finish EXIT
trap 'exit 130' INT TERM HUP
set_to ${=ON} || { print -u2 "The rules cannot be switched on: $($SYSCTL -n debug.ccd_log | grep 'stay off')"; exit 1; }
[[ "$ON" == 0* || "$($SYSCTL -n debug.ccd_stat)" == *" ranked "[1-9]* ]] ||
  print -u2 "No core ranking (AMDRyzenCPUPowerManagement 3.48.0 hands it over): only the rest rule has an effect."
set_to $RANK $REST
as_user xcrun clang -O2 "$HERE/single.c" -o "$WORK/single" || exit 1
as_user xcrun clang -O2 "$HERE/../wake-core/measure.c" -framework IOKit -framework CoreFoundation -o "$WORK/measure" || exit 1

moves() { $SYSCTL -n debug.ccd_stat | awk '{ for (i = 1; i < NF; i++) if ($i == "better" || $i == "rested") n += $(i + 1); print n + 0 }'; }
side() {
  set_to ${=2} || { print -u2 "the switches did not take $2"; return 1; }
  local before="$(moves)"
  sleep 2
  for i in {1..6}; do print "way $1 single $(as_user "$WORK/single" 100 300)"; done
  if [[ -x "$NODE" ]]; then
    for w in 4 8; do
      for i in {1..5}; do print "way $1 node$w ms $(as_user "$NODE" "$HERE/workers.js" $w 200000 | awk '{print $(NF-1)}')"; done
    done
  fi
  sleep 3
  print "way $1 rest $(as_user "$WORK/measure" watts 10)"
  print "moved $1 $(( $(moves) - before ))"
}
as_user "$WORK/single" 20 >/dev/null
for way in off on on off; do
  [[ $way == on ]] && values="$ON" || values="$OFF"
  side $way "$values" | as_user tee -a "$WORK/raw"
done
print "stat $($SYSCTL -n debug.ccd_stat)" | as_user tee -a "$WORK/raw"
as_user python3 -I - "$WORK/raw" <<'P' | as_user tee "$WORK/table"
import statistics, sys
d, moved = {}, {"off": 0, "on": 0}
for line in open(sys.argv[1]):
    f = line.split()
    if len(f) == 3 and f[0] == "moved":
        moved[f[1]] += int(f[2])
    if len(f) < 5 or f[0] != "way" or f[3] not in ("ms", "watts_average"):
        continue
    d.setdefault((f[2], f[3]), {}).setdefault(f[1], []).append(float(f[4]))
print(f"\n{'':22}{'rules off':>28}{'rules on':>28}{'change':>9}")
for (part, name), v in d.items():
    if not v.get("off") or not v.get("on"):
        continue
    off, on = statistics.median(v["off"]), statistics.median(v["on"])
    cell = lambda x, m: f"{m:.1f} ({min(x):.1f}-{max(x):.1f})"
    print(f"{part + ' ' + name:22}{cell(v['off'], off):>28}{cell(v['on'], on):>28}{100 * (on - off) / off:+8.1f}%")
print(f"{'processes moved':22}{moved['off']:>28}{moved['on']:>28}")
P
if [[ -n "$OUT" ]]; then as_user zsh -c 'cat "$1/raw" "$1/table" > "$2"' - "$WORK" "$OUT" && print "Saved in $OUT"; fi
