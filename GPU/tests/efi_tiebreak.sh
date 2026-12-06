#!/bin/zsh
# efi_tiebreak.sh - which of two OpenCore EFI partitions an install takes when OpenCore does
# not say where it started from (common.zsh: efi_running_match, efi_tiebreak), on made-up
# EFI folders. The running kexts (VCNVT_LOADED_KEXTS), the kernel (VCNVT_KERNEL_RELEASE) and
# the disk macOS runs from (VCNVT_ROOT_STORE) stand in for this Mac's. Nothing is mounted.
#
#   tests/efi_tiebreak.sh      exit 0 when every case picks as expected
emulate -L zsh
setopt no_unset
ROOT=${0:A:h:h}
source $ROOT/install/common.zsh
failed=0
W=$(mktemp -d "${TMPDIR:-/tmp}/efi-tiebreak.XXXXXX") || exit 1
trap '/bin/rm -rf -- "${W:?}"' EXIT

# kext <oc> <bundle> <id> <version> [codeless]
kext() {
  local d=$1/Kexts/$2/Contents
  mkdir -p $d/MacOS
  [[ ${5:-} == codeless ]] || : > $d/MacOS/${2%.kext}
  cat > $d/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>$3</string><key>CFBundleVersion</key><string>$4</string></dict></plist>
P
}
# config <oc> <entry>...   entry: bundle|enabled|exe|min|max|arch
config() {
  local oc=$1 e bundle en exe minv maxv arch
  shift
  {
    print '<?xml version="1.0" encoding="UTF-8"?>'
    print '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    print '<plist version="1.0"><dict><key>Kernel</key><dict><key>Add</key><array>'
    for e in "$@"; do
      IFS='|' read -r bundle en exe minv maxv arch <<< "$e"
      print "<dict><key>Arch</key><string>$arch</string><key>BundlePath</key><string>$bundle</string><key>Enabled</key><$en/><key>ExecutablePath</key><string>$exe</string><key>MaxKernel</key><string>$maxv</string><key>MinKernel</key><string>$minv</string><key>PlistPath</key><string>Contents/Info.plist</string></dict>"
    done
    print '</array></dict></dict></plist>'
  } > $oc/config.plist
}
LOADED='Index Refs Address            Size       Wired      Name (Version) UUID <Linked Against>
   60    3 0xffffff7f80a00000 0x9000     0x9000     as.vit9696.Lilu (1.7.3) 11111111-0000-0000-0000-000000000000 <8 6 5 3 2 1>
   61    0 0xffffff7f80b00000 0x9000     0x9000     as.vit9696.WhateverGreen (1.7.2) 22222222-0000-0000-0000-000000000000 <60 8 6 5 3 2 1>
   62    0 0xffffff7f80c00000 0x9000     0x9000     as.vit9696.VirtualSMC (1.3.9) 33333333-0000-0000-0000-000000000000 <60 8 6 5 3 2 1>'
export VCNVT_LOADED_KEXTS=$LOADED VCNVT_KERNEL_RELEASE=25.6.0

expect() { # name got want
  if [[ $2 == $3 ]]; then print -r -- "  ok    $1"; else print -r -- "  FAIL  $1 (expected '$3', got '$2')"; failed=1; fi
}

# The copy this Mac started from: same versions; a disabled, a codeless, a not running and
# an out-of-range entry are left out.
NEW=$W/new/EFI/OC; mkdir -p $NEW
kext $NEW Lilu.kext as.vit9696.Lilu 1.7.3
kext $NEW WhateverGreen.kext as.vit9696.WhateverGreen 1.7.2
kext $NEW VirtualSMC.kext as.vit9696.VirtualSMC 1.3.9
kext $NEW USBMap.kext com.corpnewt.USBMap 1.0 codeless
kext $NEW Absent.kext com.example.Absent 2.0
kext $NEW Old.kext as.vit9696.VirtualSMC 0.1
config $NEW 'Lilu.kext|true|Contents/MacOS/Lilu|8.0.0||Any' \
  'WhateverGreen.kext|true|Contents/MacOS/WhateverGreen|||Any' \
  'VirtualSMC.kext|true|Contents/MacOS/VirtualSMC||25.0.0|x86_64' \
  'USBMap.kext|true||||Any' 'Absent.kext|true|Contents/MacOS/Absent|||Any' \
  'Old.kext|true|Contents/MacOS/Old||20.99.99|Any' \
  'WhateverGreen.kext|false|Contents/MacOS/WhateverGreen|||Any'
expect "copy this Mac started from: 3 same, 0 other" "$(efi_running_match $NEW)" "3 0"

# An old copy on another disk: an older Lilu.
OLD=$W/old/EFI/OC; mkdir -p $OLD
kext $OLD Lilu.kext as.vit9696.Lilu 1.6.7
kext $OLD WhateverGreen.kext as.vit9696.WhateverGreen 1.7.2
config $OLD 'Lilu.kext|true|Contents/MacOS/Lilu|||Any' 'WhateverGreen.kext|true|Contents/MacOS/WhateverGreen|||Any'
expect "old copy: 1 same, 1 other" "$(efi_running_match $OLD)" "1 1"

pick() { # matchA diskA matchB diskB rootstore -> picked id or "none"
  EFI_CANDIDATES=(disk0s1 disk3s1)
  EFI_TB_MATCH=(disk0s1 "$1" disk3s1 "$3")
  EFI_TB_DISK=(disk0s1 "$2" disk3s1 "$4")
  if VCNVT_ROOT_STORE=$5 efi_tiebreak; then print -r -- $EFI_TB_ID; else print none; fi
}
expect "old copy with another Lilu loses, whatever disk macOS is on" "$(pick "1 1" disk0 "3 0" disk3 disk0s2)" disk3s1
expect "copy holding fewer running kexts loses" "$(pick "3 0" disk0 "1 0" disk3 disk3s2)" disk0s1
expect "identical copies: the one on macOS's disk, as a guess" "$(pick "3 0" disk0 "3 0" disk3 disk3s2)" disk3s1
expect "identical copies, macOS on a third disk: no pick" "$(pick "3 0" disk0 "3 0" disk3 disk5s2)" none
expect "both hold other versions: no pick" "$(pick "2 1" disk0 "2 1" disk3 disk0s2)" none
expect "no running kext in either: no pick" "$(pick "0 0" disk0 "0 0" disk3 disk0s2)" none
EFI_CANDIDATES=(disk0s1 disk3s1); EFI_TB_MATCH=(disk0s1 "3 0" disk3s1 "3 0"); EFI_TB_DISK=(disk0s1 disk0 disk3s1 disk3)
VCNVT_ROOT_STORE=disk0s2 efi_tiebreak
expect "the guess says so and names the other partition" "$([[ $EFI_TB_WHY == "a guess:"*"--efi disk3s1" ]] && print yes)" yes
exit $failed
