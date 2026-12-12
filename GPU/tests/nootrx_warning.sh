#!/bin/zsh
# nootrx_warning.sh - the decoder check's NootRX warning, on made-up Macs. It runs
# 'install/decoders.sh check' with the loaded kexts (VCNVT_LOADED_KEXTS), the display report
# (GPU_CHECK_CACHE) and the Info.plist of Apple's AMD driver (VCNVT_X6000_PLIST) standing in
# for this Mac's, and looks only at the NootRX line. Nothing is installed or changed.
#
#   tests/nootrx_warning.sh      exit 0 when every case warns as expected
emulate -L zsh
setopt no_unset
ROOT=${0:A:h:h}
failed=0
W=$(mktemp -d "${TMPDIR:-/tmp}/nootrx-warning.XXXXXX") || exit 1
trap '/bin/rm -rf -- "${W:?}"' EXIT

# Apple's AMDRadeonX6000.kext matches these cards on its own (its Navi 21 and Navi 23 lists,
# macOS 26.7.3).
cat > $W/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>IOKitPersonalities</key><dict>
<key>Navi21</key><dict><key>IOPCIMatch</key><string>0x73A21002 0x73AB1002 0x73BF1002 0x73A31002</string></dict>
<key>Navi23</key><dict><key>IOPCIMatch</key><string>0x73E31002 0x73FF1002 0x73E01002</string></dict>
</dict></dict></plist>
EOF

display() { # model device-id  -> a display report with that one AMD card
  print -r -- "Graphics/Displays:

    $1:

      Chipset Model: $1
      Type: GPU
      Bus: PCIe
      PCIe Lane Width: x16
      VRAM (Total): 8 GB
      Vendor: AMD (0x1002)
      Device ID: $2
      Revision ID: 0x00c7
"
}

NOOTRX='   70    0 0xffffff7f8a1c3000 0x2e000    0x2e000    org.ChefKiss.NootRX (1.0.0) 1C6B7D2A-0000-0000-0000-000000000000 <66 9 8 7 6 3 2 1>'
NONE='Index Refs Address            Size       Wired      Name (Version) UUID <Linked Against>'

case_check() { # name kexts model device-id plist expected(native|other|none)
  local name=$1 kexts=$2 model=$3 id=$4 plist=$5 want=$6 cache=$W/cache-$RANDOM line got
  mkdir -m 700 $cache
  display "$model" "$id" > $cache/displays
  line=$(VCNVT_LOADED_KEXTS=$kexts GPU_CHECK_CACHE=$cache VCNVT_X6000_PLIST=$plist \
    zsh $ROOT/install/decoders.sh check 2>/dev/null | grep -F '  NootRX: ')
  case $line in
    "") got=none ;;
    *"warn  NootRX: NootRX is loaded, but $model (${(L)id}) is supported by Apple's driver without it."*"start with WhateverGreen"*) got=native ;;
    *"warn  NootRX: NootRX is loaded. It replaces"*) got=other ;;
    *) got="unexpected: $line" ;;
  esac
  if [[ $got == $want ]]; then
    print -r -- "  ok    $name"
  else
    print -r -- "  FAIL  $name (expected $want, got $got)"
    failed=1
  fi
}

case_check "RX 6600 (0x73ff) with NootRX: native card, WhateverGreen advice" "$NOOTRX" "AMD Radeon RX 6600" 0x73ff $W/Info.plist native
case_check "RX 6800 XT (0x73BF, upper case) with NootRX: native card" "$NOOTRX" "AMD Radeon RX 6800 XT" 0x73BF $W/Info.plist native
case_check "RX 6900 XT XTXH (0x73af) with NootRX: not native, plain warning" "$NOOTRX" "AMD Radeon RX 6900 XT" 0x73af $W/Info.plist other
case_check "RX 6650 XT (0x73ef) with NootRX: not native, plain warning" "$NOOTRX" "AMD Radeon RX 6650 XT" 0x73ef $W/Info.plist other
case_check "driver Info.plist unreadable: plain warning" "$NOOTRX" "AMD Radeon RX 6600" 0x73ff $W/missing.plist other
case_check "RX 6600 without NootRX: no NootRX line" "$NONE" "AMD Radeon RX 6600" 0x73ff $W/Info.plist none
exit $failed
