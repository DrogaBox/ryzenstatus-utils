#!/bin/zsh
# decoders_snapshot.sh [folder with the plug-ins] - install/decoders.sh install, repair and
# uninstall against a made-up Mac: a folder for the system volume, folders for its snapshots,
# and stand-ins for diskutil, mount, mount_apfs, umount, bless, csrutil and chown that read and
# write them. decoders.sh takes the stand-ins only when it does not run as root (VCNVT_TEST_BIN
# there), so nothing touches the real system volume and nothing needs root. It checks that:
#   - uninstall and install leave the Mac booting a new snapshot that holds what was asked, and
#     leave nothing mounted; the snapshot the Mac booted is read at / (APFS refuses to mount it
#     twice), any other one is mounted to be read;
#   - a volume that is not the system the Mac boots next (another macOS, other Apple files) is
#     refused before anything changes (exit 7), and so is one set to go back to another
#     snapshot;
#   - a bless that fails, that leaves the root snapshot where it was, that makes a system
#     without boot.efi, or that leaves a revert on the old snapshot ends in failure with the
#     Mac set back to the snapshot it was going to boot, and the run (repair too) can be made
#     again; other differences in Apple's plug-ins are still refused;
#   - a diskutil without RootTo and RevertTo is "cannot tell": no failure, no rollback and no
#     "do not restart" from that alone; a Mac that boots no snapshot is refused before any
#     mount;
#   - uninstall makes no snapshot when there is nothing to remove, and makes one when only the
#     snapshot the Mac boots next still holds the plug-ins;
#   - another volume, or a read-only mount, on the mount point is refused;
#   - install and repair refuse while a macOS update is staged (exit 8); uninstall goes on;
#   - uninstall --sealed sets the Mac back on Apple's sealed snapshot without changing the
#     volume, and refuses one of another macOS, one that holds our plug-ins, or one whose boot
#     files differ from the next-boot snapshot's (the rollback would not be safe);
#   - repair restores Apple's plug-ins from Apple's sealed snapshot of this macOS.
# The install and repair cases run decoders.sh's checks of this Mac (GPU, AMFI, the loader);
# they are skipped when those do not pass here.
# Needs decode/build (decode/build.sh); skips without it. Must not run as root.
# Exit status 0 = all passed.
emulate -L zsh
setopt no_unset
ROOT=${0:A:h:h}
D=$ROOT/install/decoders.sh
B=${1:-$ROOT/decode/build}
(( EUID != 0 )) || { print -u2 "run this as a normal user: as root decoders.sh ignores the stand-ins and works on the real system volume"; exit 1; }
[[ -d $B/AV1VCNDecoder.bundle && -d $B/VP9VCNDecoder.bundle ]] || { print "skip: no plug-ins in $B (run decode/build.sh)"; exit 0; }
B=${B:A}

BUILD=$(/usr/bin/sw_vers -buildVersion)
PRODUCT=$(/usr/bin/sw_vers -productVersion)
PLUG=System/Library/Video/Plug-Ins
LINKS=System/Volumes/macOS/System/Library/Video/Plug-Ins
U_ORIG=11111111-1111-1111-1111-111111111111
U_BOOT=22222222-2222-2222-2222-222222222222
U_MSU=44444444-4444-4444-4444-444444444444
ORIG_NAME=com.apple.os.update-$(printf 'A%.0s' {1..64})
BOOT_NAME=com.apple.bless.AAAAAAAA-0000-0000-0000-000000000000
MSU_NAME=com.apple.os.update-MSUPrepareUpdate
VOL=/dev/disk9s1
CACHE=$(/usr/bin/mktemp -d /private/var/tmp/decsnap-cache.XXXXXX)
W=""
pass=0; fail=0; skipped=0
ok() { print -r -- "PASS $1"; pass=$((pass + 1)); }
no() {
  print -r -- "FAIL $1"; fail=$((fail + 1))
  [[ -f ${W:-/nonexistent}/out.txt ]] && sed 's/^/     | /' $W/out.txt | tail -${DECSNAP_LINES:-15}
}
check() { if eval "$2"; then ok "$1"; else no "$1"; fi; }

# A tree that looks like a system volume: macOS version, boot.efi, a kernel collection, one
# extension, five of Apple's video plug-ins, and with-ours=1 AV1 and VP9 with their links for
# apps that also encode.
make_tree() { # folder with-ours(0|1) [build]
  local t=$1 b
  mkdir -p $t/System/Library/CoreServices $t/System/Library/KernelCollections $t/System/Library/Extensions/A.kext $t/$PLUG
  cat > $t/System/Library/CoreServices/SystemVersion.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>ProductBuildVersion</key><string>${3:-$BUILD}</string><key>ProductUserVisibleVersion</key><string>$PRODUCT</string></dict></plist>
EOF
  print efi > $t/System/Library/CoreServices/boot.efi
  print kc > $t/System/Library/KernelCollections/BootKernelExtensions.kc
  for b in AppleGVAHEVCDecoder AppleGVAVPXDecoder AppleVideoDecoder AppleProResCodec VCPHEVC; do
    mkdir -p $t/$PLUG/$b.bundle/Contents; print x > $t/$PLUG/$b.bundle/Contents/Info.plist
  done
  if [[ $2 == 1 ]]; then
    mkdir -p $t/$LINKS
    for b in AV1VCNDecoder VP9VCNDecoder; do
      ditto $B/$b.bundle $t/$PLUG/$b.bundle
      ln -s /$PLUG/$b.bundle $t/$LINKS/$b.bundle
    done
  fi
}

# A new made-up Mac: the system volume and the snapshot it boots (BOOT, the root) hold the same
# system; Apple's sealed snapshot (ORIG) holds Apple's system only.
new_world() { # with-ours-in-volume-and-snapshot(0|1)
  W=$(/usr/bin/mktemp -d /private/var/tmp/decsnap.XXXXXX)
  mkdir -p $W/bin $W/snaps $W/mnt1
  mkdir -m 755 $W/records
  make_tree $W/live $1
  make_tree $W/snaps/$ORIG_NAME 0
  # Apple's sealed snapshot is older: its plug-ins carry another date than the volume's
  touch -t 202001010000 $W/snaps/$ORIG_NAME/$PLUG/*.bundle
  ditto $W/live $W/snaps/$BOOT_NAME
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' $U_ORIG $ORIG_NAME 100 0 0 0 $U_BOOT $BOOT_NAME 200 1 1 0 > $W/snaps.tsv
  print -r -- $U_BOOT > $W/booted
  : > $W/mounts; : > $W/snapmounts; : > $W/calls
  stubs
}
# put_tsv field value for one snapshot: set_snap uuid column value
set_snap() {
  awk -F'\t' -v OFS='\t' -v u=$1 -v c=$2 -v x=$3 '{ if ($1 == u) $c = x; print }' $W/snaps.tsv > $W/t.new && mv $W/t.new $W/snaps.tsv
}

stubs() {
  cat > $W/bin/diskutil <<'EOS'
#!/bin/zsh
W=${0:A:h:h}
print -r -- "diskutil $*" >> $W/calls
if [[ $1 == info ]]; then
  # an empty booted file: the Mac boots the system volume itself, not a snapshot
  if [[ -s $W/booted ]]; then
    print "   Device Node:               /dev/disk9s1s1"
    print "   APFS Snapshot UUID:        $(<$W/booted)"
  else
    print "   Device Node:               /dev/disk9s1"
  fi
  exit 0
fi
if [[ $1 == apfs && $2 == listSnapshots && $3 == -plist ]]; then
  # as diskutil: a volume without a mount point has no list
  if [[ $4 == /dev/disk9s1 ]] && ! grep -q '^/dev/disk9s1 on ' $W/mounts; then
    print "Error getting list of snapshots for APFS Volume: A disk with a mount point is required (-69854)"
    exit 1
  fi
  tf() { if (( $1 )); then print -rn '<true/>'; else print -rn '<false/>'; fi; }
  print -r '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Snapshots</key><array>'
  while IFS=$'\t' read -r u n x r p v; do
    # STUB_DISKUTIL=norootkey: a diskutil that gives no RootTo and no RevertTo
    if [[ ${STUB_DISKUTIL:-} == norootkey ]]; then flags=""
    else flags="<key>RevertTo</key>$(tf $v)<key>RootTo</key>$(tf $r)"; fi
    print -r "<dict><key>LimitingContainerShrink</key><false/><key>Purgeable</key>$(tf $p)$flags<key>SnapshotName</key><string>$n</string><key>SnapshotUUID</key><string>$u</string><key>SnapshotXID</key><integer>$x</integer></dict>"
  done < $W/snaps.tsv
  print -r '</array></dict></plist>'
  exit 0
fi
exit 1
EOS
  cat > $W/bin/mount <<'EOS'
#!/bin/zsh
W=${0:A:h:h}
if (( $# == 0 )); then cat $W/mounts; exit 0; fi
print -r -- "mount $*" >> $W/calls
dir=${@[-1]}; vol=${@[-2]}
[[ $vol == /dev/disk9s1 ]] || exit 1
rmdir $dir 2>/dev/null || exit 1
ln -s $W/live $dir
print -r -- "$vol on $dir (apfs, local, journaled, nobrowse)" >> $W/mounts
EOS
  cat > $W/bin/mount_apfs <<'EOS'
#!/bin/zsh
W=${0:A:h:h}
print -r -- "mount_apfs $*" >> $W/calls
[[ $1 == -s ]] || exit 1
name=$2; dir=${@[-1]}
[[ -d $W/snaps/$name ]] || exit 1
# the snapshot the Mac booted is mounted at / already: APFS refuses a second mount
booted=$(awk -F'\t' -v u=$(<$W/booted) '$1 == u { print $2 }' $W/snaps.tsv)
[[ $name == $booted ]] && { print -u2 "mount_apfs: Resource busy"; exit 75; }
rmdir $dir || exit 1
ln -s $W/snaps/$name $dir
print -r -- "$name on $dir ." >> $W/snapmounts
EOS
  cat > $W/bin/umount <<'EOS'
#!/bin/zsh
W=${0:A:h:h}
print -r -- "umount $*" >> $W/calls
dir=$1
[[ -L $dir ]] || exit 1
rm -f $dir; mkdir -p $dir
grep -v -F " on $dir (" $W/mounts > $W/m.new; mv $W/m.new $W/mounts
grep -v -F " on $dir ." $W/snapmounts > $W/s.new; mv $W/s.new $W/snapmounts
exit 0
EOS
  cat > $W/bin/csrutil <<'EOS'
#!/bin/zsh
print "Authenticated Root status: disabled"
EOS
  printf '#!/bin/zsh\nexit 0\n' > $W/bin/chown
  cat > $W/bin/bless <<'EOS'
#!/bin/zsh
W=${0:A:h:h}
print -r -- "bless $*" >> $W/calls
mode=${STUB_BLESS:-ok}
tsv() { awk -F'\t' -v OFS='\t' "$@" $W/snaps.tsv > $W/t.new && mv $W/t.new $W/snaps.tsv; }
setroot() { tsv -v u=$1 '{ $4 = ($1 == u) ? 1 : 0; print }'; }
if [[ $1 == --mount ]]; then
  # only the system volume, mounted writable where decoders.sh mounts it
  [[ $2 == $VCNVT_TEST_MNT && -L $2 ]] || { print -u2 "bless: $2 is not the writable system volume"; exit 1; }
  if [[ ${@[-1]} == --last-sealed-snapshot ]]; then
    [[ $mode == sealfail ]] && exit 1
    [[ $mode == sealnoroot ]] && exit 0
    # "sealother": bless moves the root, but not to Apple's sealed snapshot
    [[ $mode == sealother ]] && { setroot none; exit 0; }
    setroot $(awk -F'\t' '$2 ~ /^com\.apple\.os\.update-/ && length($2) == 84 { print $1 }' $W/snaps.tsv | tail -1)
    exit 0
  fi
  if [[ $3 == --snapshot ]]; then
    [[ ${STUB_ROLLBACK:-} == fail ]] && exit 1
    setroot $4
    exit 0
  fi
  exit 1
fi
[[ $1 == --folder && $2 == $VCNVT_TEST_MNT/System/Library/CoreServices && ${@[-1]} == --create-snapshot ]] || exit 1
[[ $mode == fail ]] && exit 1
n=com.apple.bless.NEW$RANDOM$RANDOM
u=33333333-3333-3333-3333-$(printf '%012d' $RANDOM$RANDOM)
x=$(( $(wc -l < $W/snaps.tsv) * 100 + 100 ))
ditto $W/live $W/snaps/$n
[[ $mode == broken ]] && rm -f $W/snaps/$n/System/Library/CoreServices/boot.efi
# "nolinks": the new snapshot lacks the links for apps that also encode; "keeplinks": it still
# has one the volume no longer has
links=System/Volumes/macOS/System/Library/Video/Plug-Ins
[[ $mode == nolinks ]] && rm -f $W/snaps/$n/$links/*(N@)
[[ $mode == keeplinks ]] && { mkdir -p $W/snaps/$n/$links; ln -sf /System/Library/Video/Plug-Ins/AV1VCNDecoder.bundle $W/snaps/$n/$links/AV1VCNDecoder.bundle; }
if [[ $mode == noroot ]]; then
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' $u $n $x 0 1 0 >> $W/snaps.tsv
  exit 0
fi
# the new snapshot becomes the root; a revert that was set moves to it, except "revertkeep"
had=$(awk -F'\t' '$6 == 1' $W/snaps.tsv | wc -l)
if [[ $mode == revertkeep ]]; then rv=0; else rv=$(( had > 0 )); tsv '{ $6 = 0; print }'; fi
tsv '{ $4 = 0; print }'
printf '%s\t%s\t%s\t%s\t%s\t%s\n' $u $n $x 1 1 $rv >> $W/snaps.tsv
[[ $mode == failafterroot ]] && exit 1
exit 0
EOS
  chmod +x $W/bin/*
}

run_engine() { # [STUB_NAME=value for the stand-ins...] arguments for decoders.sh
  local -a vars=()
  while [[ ${1:-} == STUB_*=* ]]; do vars+=($1); shift; done
  # stand-ins of decoders.sh run as children of it, so the STUB_ variables reach them
  env -u VCNVT_LEGACY_DECODERS -u VCNVT_JPEG_DECODER -u GPU_APP_ROOT -u GPU_CHECK_JSON_TO $vars \
    VCNVT_TEST_BIN=$W/bin VCNVT_TEST_MNT=$W/mnt1 VCNVT_TEST_ROOT=$W/snaps/$BOOT_NAME \
    VCNVT_FAKE_RECORDS=$W/records GPU_CHECK_CACHE=$CACHE \
    /bin/zsh $D "$@" --bundles $B > $W/out.txt 2>&1
}
root_uuid() { awk -F'\t' '$4 == 1 { print $1 }' $W/snaps.tsv; }
root_name() { awk -F'\t' '$4 == 1 { print $2 }' $W/snaps.tsv; }
creates() { grep -c -- '--create-snapshot' $W/calls; }
blesses() { grep -c '^bless' $W/calls; }
# nothing of this run left mounted: the system volume, a snapshot, a folder for one
unmounted() { [[ ! -s $W/mounts && ! -s $W/snapmounts && -z "$(print -l -- $W/vcn-snapshot.*(N))" && ! -L $W/mnt1 ]]; }
has_ours() { [[ -e $1/$PLUG/AV1VCNDecoder.bundle || -e $1/$PLUG/VP9VCNDecoder.bundle ]]; }
both_ours() { [[ -f $1/$PLUG/AV1VCNDecoder.bundle/Contents/Info.plist && -f $1/$PLUG/VP9VCNDecoder.bundle/Contents/Info.plist ]]; }
has_links() { [[ -L $1/$LINKS/AV1VCNDecoder.bundle || -L $1/$LINKS/VP9VCNDecoder.bundle ]]; }
both_links() { [[ $(readlink $1/$LINKS/AV1VCNDecoder.bundle) == /$PLUG/AV1VCNDecoder.bundle && $(readlink $1/$LINKS/VP9VCNDecoder.bundle) == /$PLUG/VP9VCNDecoder.bundle ]]; }
cleanup() { [[ -n ${DECSNAP_KEEP:-} ]] && { print "     (kept: $W)"; return; }; /bin/rm -rf -- $W; }

# 1. uninstall from a volume that matches the snapshot the Mac boots
new_world 1
run_engine uninstall; rc=$?
check "uninstall: succeeds" "[[ $rc -eq 0 ]]"
check "uninstall: the plug-ins are gone from the volume, Apple's five are all there" "! has_ours $W/live && [[ \$(print -l $W/live/$PLUG/*.bundle | wc -l) -eq 5 ]]"
check "uninstall: the Mac boots a new snapshot that holds none of them" "[[ \$(root_uuid) != $U_BOOT && -n \$(root_uuid) && \$(creates) -eq 1 ]] && ! has_ours $W/snaps/\$(root_name)"
check "uninstall: the booted snapshot is read at /, not mounted a second time" "! grep -q 'mount_apfs -s $BOOT_NAME' $W/calls"
check "uninstall: the older snapshots are kept" "[[ -d $W/snaps/$BOOT_NAME && -d $W/snaps/$ORIG_NAME ]]"
check "uninstall: nothing is left mounted" unmounted
check "uninstall: logged, and the removal recorded" "grep -q 'boots com.apple.bless.NEW.* next' $W/mnt1.log && grep -qx 'action=remove' $W/records/installed-decoders.txt"
cleanup

# 2. the volume is not the system the Mac boots next: one of Apple's plug-ins differs
new_world 1
rm -rf $W/live/$PLUG/AppleVideoDecoder.bundle
run_engine uninstall; rc=$?
check "volume with other Apple plug-ins: uninstall refused (exit 7), it says why" "[[ $rc -eq 7 ]] && grep -q 'not the system this Mac boots next' $W/out.txt"
check "volume with other Apple plug-ins: no snapshot, root unchanged, plug-ins still there, nothing mounted" "[[ \$(blesses) -eq 0 && \$(root_uuid) == $U_BOOT ]] && both_ours $W/live && unmounted"
cleanup
new_world 1
mkdir -p $W/live/System/Library/Extensions/B.kext
run_engine uninstall; rc=$?
check "volume with another extension: uninstall refused (exit 7)" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]]"
cleanup

# 3. bless says yes but the root snapshot did not change
new_world 1
run_engine STUB_BLESS=noroot uninstall; rc=$?
check "bless that changes no root: uninstall fails, the Mac still boots the snapshot it did, nothing mounted" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q 'not set to boot a new snapshot' $W/out.txt && unmounted"
cleanup

# the links for apps that also encode go with the plug-ins
new_world 1
run_engine uninstall; rc=$?
check "uninstall: the links go too, on the volume and in the new snapshot" "[[ $rc -eq 0 ]] && ! has_links $W/live && ! has_links $W/snaps/\$(root_name) && [[ ! -e $W/live/System/Volumes/macOS ]]"
cleanup
new_world 1
run_engine STUB_BLESS=keeplinks uninstall; rc=$?
check "a new snapshot that still holds a link: uninstall fails, says so, the root is set back" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q 'still holds the link' $W/out.txt && unmounted"
cleanup

# 4. bless makes a system without boot.efi
new_world 1
run_engine STUB_BLESS=broken uninstall; rc=$?
check "a new snapshot without boot.efi: uninstall fails and says so" "[[ $rc -ne 0 ]] && grep -q 'no boot.efi' $W/out.txt"
check "a new snapshot without boot.efi: the root is set back to the snapshot it was" "grep -q -- '--snapshot $U_BOOT' $W/calls && [[ \$(root_uuid) == $U_BOOT ]] && unmounted"
cleanup

# 5. bless fails; the same uninstall then runs again (the volume no longer holds the plug-ins,
#    the snapshot the Mac boots next still does)
new_world 1
run_engine STUB_BLESS=fail uninstall; rc=$?
check "bless that fails: uninstall fails, says no snapshot was made, root unchanged" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q 'no boot snapshot was made' $W/out.txt && unmounted"
run_engine uninstall; rc=$?
check "after a failed bless the uninstall runs again and the Mac boots a snapshot without the plug-ins" "[[ $rc -eq 0 && \$(root_uuid) != $U_BOOT ]] && ! has_ours $W/snaps/\$(root_name) && unmounted"
cleanup
new_world 1
run_engine STUB_BLESS=failafterroot uninstall; rc=$?
check "bless that fails after setting a new root: the root is set back" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q -- '--snapshot $U_BOOT' $W/calls"
cleanup
new_world 1
run_engine STUB_BLESS=broken STUB_ROLLBACK=fail uninstall; rc=$?
check "the root cannot be set back: it fails and says not to restart, with the command to run" "[[ $rc -ne 0 ]] && grep -q 'COULD NOT set this Mac back' $W/out.txt && grep -q 'Do not restart' $W/out.txt && grep -q 'bless --mount $W/mnt1 --snapshot $U_BOOT' $W/out.txt"
cleanup

# 6. nothing to remove
new_world 0
run_engine uninstall; rc=$?
check "nothing to remove: ok, and no snapshot is made" "[[ $rc -eq 0 && \$(blesses) -eq 0 && \$(root_uuid) == $U_BOOT ]] && unmounted"
cleanup

# 7. the mount point already holds something
new_world 1
print -r -- "/dev/disk4s1 on $W/mnt1 (apfs, local, journaled)" > $W/mounts
run_engine uninstall; rc=$?
check "another volume on the mount point: refused, nothing changed" "[[ $rc -ne 0 && \$(blesses) -eq 0 ]] && both_ours $W/live && grep -q 'not the system volume' $W/out.txt"
cleanup
new_world 1
rmdir $W/mnt1; ln -s $W/live $W/mnt1
print -r -- "$VOL on $W/mnt1 (apfs, local, read-only, journaled, nobrowse)" > $W/mounts
run_engine uninstall; rc=$?
check "the system volume mounted read-only on the mount point: refused, nothing changed" "[[ $rc -ne 0 && \$(blesses) -eq 0 ]] && both_ours $W/live && grep -q 'read-only' $W/out.txt"
cleanup
new_world 1
rmdir $W/mnt1; ln -s $W/live $W/mnt1
print -r -- "$VOL on $W/mnt1 (apfs, local, journaled, nobrowse)" > $W/mounts
run_engine uninstall; rc=$?
check "the system volume already mounted writable: used, and left mounted" "[[ $rc -eq 0 && \$(creates) -eq 1 ]] && ! has_ours $W/live && grep -q '^$VOL on $W/mnt1 ' $W/mounts"
cleanup

# 8. the volume holds another macOS than the one that runs (an update was written to it): the
#    case that made a snapshot that did not boot
new_world 1
sed -i '' "s/<string>$BUILD</<string>99Z999</" $W/live/System/Library/CoreServices/SystemVersion.plist
run_engine uninstall; rc=$?
check "volume of another macOS: uninstall refused (exit 7), both builds named" "[[ $rc -eq 7 ]] && grep -q 'holds macOS' $W/out.txt && grep -q '99Z999' $W/out.txt && grep -q '$BUILD' $W/out.txt"
check "volume of another macOS: no snapshot, root unchanged, nothing mounted, volume untouched" "[[ \$(blesses) -eq 0 && \$(root_uuid) == $U_BOOT ]] && unmounted && both_ours $W/live"
check "volume of another macOS: the refusal names uninstall --sealed" "grep -q 'uninstall --sealed' $W/out.txt"
run_engine uninstall --sealed; rc=$?
check "uninstall --sealed: the Mac boots Apple's sealed snapshot next; the volume is not changed" "[[ $rc -eq 0 && \$(root_uuid) == $U_ORIG ]] && both_ours $W/live && ! grep -q -- '--create-snapshot' $W/calls"
check "uninstall --sealed: bless gets the volume mounted writable, nothing is left mounted, the removal is recorded" "grep -q -- 'bless --mount $W/mnt1 --bootefi --last-sealed-snapshot' $W/calls && unmounted && grep -qx 'action=remove' $W/records/installed-decoders.txt"
run_engine uninstall --sealed; rc=$?
check "uninstall --sealed a second time: nothing to do" "[[ $rc -eq 0 && \$(grep -c -- '--last-sealed-snapshot' $W/calls) -eq 1 ]] && grep -q 'nothing to do' $W/out.txt"
cleanup

# 9. uninstall --sealed refuses a sealed snapshot that is not Apple's system of this macOS, and
#    sets the root back when bless does not move it
new_world 1
sed -i '' "s/<string>$BUILD</<string>99Z999</" $W/snaps/$ORIG_NAME/System/Library/CoreServices/SystemVersion.plist
run_engine uninstall --sealed; rc=$?
check "uninstall --sealed: a sealed snapshot of another macOS is refused (exit 5)" "[[ $rc -eq 5 && \$(blesses) -eq 0 && \$(root_uuid) == $U_BOOT ]] && unmounted"
cleanup
new_world 1
ditto $B/AV1VCNDecoder.bundle $W/snaps/$ORIG_NAME/$PLUG/AV1VCNDecoder.bundle
run_engine uninstall --sealed; rc=$?
check "uninstall --sealed: a sealed snapshot that holds a plug-in of ours is refused (exit 5)" "[[ $rc -eq 5 && \$(blesses) -eq 0 ]]"
cleanup
new_world 1
printf '%s\t%s\t%s\t%s\t%s\t%s\n' $U_MSU $MSU_NAME 50 0 0 0 | cat - $W/snaps.tsv > $W/t.new && mv $W/t.new $W/snaps.tsv
run_engine uninstall --sealed; rc=$?
check "uninstall --sealed: the MSUPrepareUpdate snapshot is not taken for Apple's sealed one" "[[ $rc -eq 0 && \$(root_uuid) == $U_ORIG ]]"
cleanup
new_world 1
run_engine STUB_BLESS=sealnoroot uninstall --sealed; rc=$?
check "uninstall --sealed: bless that does not move the root fails, root unchanged" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && unmounted"
cleanup

# 10. Software Update has staged an update, or set the volume to go back to another snapshot
new_world 1
printf '%s\t%s\t%s\t%s\t%s\t%s\n' $U_MSU $MSU_NAME 400 0 0 0 >> $W/snaps.tsv
run_engine uninstall; rc=$?
check "update staged: uninstall goes on, with a warning in the log" "[[ $rc -eq 0 && \$(creates) -eq 1 ]] && grep -q 'update is staged' $W/mnt1.log"
cleanup
new_world 1
set_snap $U_ORIG 6 1
run_engine uninstall; rc=$?
check "volume set to go back to another snapshot: uninstall refused (exit 7) before any change" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]] && both_ours $W/live && grep -q 'go back to snapshot $ORIG_NAME' $W/out.txt"
cleanup
new_world 1
set_snap $U_BOOT 6 1
run_engine uninstall; rc=$?
check "a revert on the booted snapshot that bless moves to the new one: uninstall succeeds" "[[ $rc -eq 0 && \$(root_uuid) != $U_BOOT ]] && unmounted"
cleanup
new_world 1
set_snap $U_BOOT 6 1
run_engine STUB_BLESS=revertkeep uninstall; rc=$?
check "a revert left on the old snapshot after bless: uninstall fails and the root is set back" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q 'go back to' $W/out.txt && unmounted"
cleanup

# 12. the plug-ins folder may differ from the snapshot the Mac boots next only as a repair
#     changes it (Apple's plug-ins as in Apple's sealed snapshot): anything else is refused
new_world 1
rm -rf $W/snaps/$BOOT_NAME/$PLUG/AppleGVAHEVCDecoder.bundle
print other > $W/live/$PLUG/AppleGVAHEVCDecoder.bundle/Contents/Info.plist
run_engine uninstall; rc=$?
check "an Apple plug-in the snapshot lacks, on the volume with other files than in Apple's sealed snapshot: refused (exit 7)" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]] && grep -q 'AppleGVAHEVCDecoder.bundle differs' $W/out.txt && unmounted"
cleanup
new_world 1
mkdir -p $W/live/$PLUG/Foreign.bundle/Contents; print x > $W/live/$PLUG/Foreign.bundle/Contents/Info.plist
run_engine uninstall; rc=$?
check "a plug-in neither the snapshot nor Apple's sealed snapshot has: refused (exit 7)" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]] && both_ours $W/live"
cleanup

# 13. a diskutil that does not give RootTo and RevertTo (not checked on every Sequoia build): a
#     missing key is "cannot tell", never a failure or a "do not restart"
new_world 1
run_engine STUB_DISKUTIL=norootkey uninstall; rc=$?
check "no RootTo: uninstall succeeds, says what it could not check, a new snapshot is made" "[[ $rc -eq 0 && \$(creates) -eq 1 ]] && grep -q 'no RootTo' $W/out.txt && ! grep -q -i 'do not restart' $W/out.txt && ! has_ours $W/snaps/\$(root_name)"
cleanup
new_world 1
run_engine STUB_DISKUTIL=norootkey STUB_BLESS=broken uninstall; rc=$?
check "no RootTo, a new snapshot without boot.efi: fails, the Mac is set back to the booted snapshot, no 'do not restart'" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q -- '--snapshot $U_BOOT' $W/calls && grep -q 'could not be checked' $W/out.txt && ! grep -q -i 'do not restart' $W/out.txt && unmounted"
cleanup
new_world 1
run_engine STUB_DISKUTIL=norootkey STUB_BLESS=fail uninstall; rc=$?
check "no RootTo, bless fails: fails without setting anything back, no 'do not restart'" "[[ $rc -ne 0 ]] && ! grep -q -- '--snapshot' $W/calls && ! grep -q -i 'do not restart' $W/out.txt && unmounted"
cleanup
new_world 1
run_engine STUB_DISKUTIL=norootkey STUB_BLESS=noroot uninstall; rc=$?
check "no RootTo, bless succeeds with a snapshot that is not the root: taken from bless, not reported as a failure" "[[ $rc -eq 0 ]] && ! grep -q -i 'do not restart' $W/out.txt"
cleanup
new_world 1
run_engine STUB_DISKUTIL=norootkey uninstall --sealed; rc=$?
check "no RootTo: uninstall --sealed succeeds and says it took the root from bless" "[[ $rc -eq 0 && \$(root_uuid) == $U_ORIG ]] && grep -q 'taken from bless' $W/out.txt"
cleanup

# 14. a Mac that boots the system volume itself, not a snapshot: refused before anything is
#     mounted
new_world 1
: > $W/booted
run_engine uninstall; rc=$?
check "a Mac that boots no snapshot: uninstall refused (exit 7) before any mount, and says why" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]] && ! grep -q '^mount ' $W/calls && grep -q 'does not boot a snapshot' $W/out.txt && both_ours $W/live"
run_engine uninstall --sealed; rc=$?
check "a Mac that boots no snapshot: uninstall --sealed refused too (exit 7)" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]]"
cleanup

# 15. uninstall --sealed only when setting the Mac back afterwards is safe
new_world 1
print efi2 > $W/snaps/$ORIG_NAME/System/Library/CoreServices/boot.efi
run_engine uninstall --sealed; rc=$?
check "uninstall --sealed: a sealed snapshot with other boot files than the next-boot snapshot is refused (exit 5)" "[[ $rc -eq 5 && \$(blesses) -eq 0 && \$(root_uuid) == $U_BOOT ]] && grep -q 'same boot files' $W/out.txt && unmounted"
cleanup
new_world 1
run_engine STUB_BLESS=sealother uninstall --sealed; rc=$?
check "uninstall --sealed: bless that moves the root elsewhere fails, the root is set back" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q -- '--snapshot $U_BOOT' $W/calls && unmounted"
cleanup

# 11. install and repair: they run decoders.sh's checks of this Mac first
new_world 0
run_engine install --force; rc=$?
if [[ $rc -eq 2 ]]; then
  print "skip install and repair: this Mac's checks do not pass ($(grep -m1 FAIL $W/out.txt))"
  skipped=1
  cleanup
else
  check "install: succeeds; the volume and the new snapshot hold both plug-ins and their links" "[[ $rc -eq 0 ]] && both_ours $W/live && both_ours $W/snaps/\$(root_name) && both_links $W/live && both_links $W/snaps/\$(root_name) && [[ \$(root_uuid) != $U_BOOT ]]"
  check "install: nothing is left mounted, the install recorded" "unmounted && grep -qx 'action=install' $W/records/installed-decoders.txt"
  first=$(root_name)
  run_engine install --force; rc=$?
  check "a second install in the same boot compares with the snapshot the first one blessed (mounted, then unmounted)" "[[ $rc -eq 0 && \$(root_name) != $first ]] && grep -q 'mount_apfs -s $first' $W/calls && unmounted"
  cleanup

  new_world 0
  run_engine STUB_BLESS=nolinks install --force; rc=$?
  check "a new snapshot without the links: install fails, says so, the root is set back" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT ]] && grep -q 'lacks the link' $W/out.txt && unmounted"
  cleanup

  new_world 0
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' $U_MSU $MSU_NAME 400 0 0 0 >> $W/snaps.tsv
  run_engine install --force; rc=$?
  check "update staged: install refused (exit 8), says how to stop it, nothing changed" "[[ $rc -eq 8 && \$(blesses) -eq 0 ]] && ! has_ours $W/live && grep -q 'AutomaticDownload' $W/out.txt && unmounted"
  cleanup

  new_world 1
  sed -i '' "s/<string>$BUILD</<string>99Z999</" $W/live/System/Library/CoreServices/SystemVersion.plist
  run_engine install --force; rc=$?
  check "volume of another macOS: install refused (exit 7)" "[[ $rc -eq 7 && \$(blesses) -eq 0 ]]"
  cleanup

  # Apple's HEVC plug-in missing from the volume and from the snapshot the Mac boots: repair
  new_world 0
  rm -rf $W/live/$PLUG/AppleGVAHEVCDecoder.bundle $W/snaps/$BOOT_NAME/$PLUG/AppleGVAHEVCDecoder.bundle
  run_engine repair --force; rc=$?
  check "repair: Apple's plug-in comes back from the sealed snapshot, the new snapshot holds it and both of ours" "[[ $rc -eq 0 && -f $W/live/$PLUG/AppleGVAHEVCDecoder.bundle/Contents/Info.plist && \$(root_uuid) != $U_BOOT ]] && [[ -d $W/snaps/\$(root_name)/$PLUG/AppleGVAHEVCDecoder.bundle ]] && both_ours $W/snaps/\$(root_name) && unmounted"
  cleanup
  new_world 0
  rm -rf $W/live/$PLUG/AppleGVAHEVCDecoder.bundle $W/snaps/$BOOT_NAME/$PLUG/AppleGVAHEVCDecoder.bundle
  sed -i '' "s/<string>$BUILD</<string>99Z999</" $W/snaps/$ORIG_NAME/System/Library/CoreServices/SystemVersion.plist
  run_engine repair --force; rc=$?
  check "repair: a sealed snapshot of another macOS is not copied from (exit 5)" "[[ $rc -eq 5 && \$(blesses) -eq 0 ]] && [[ ! -e $W/live/$PLUG/AppleGVAHEVCDecoder.bundle ]] && unmounted"
  cleanup
  new_world 0
  rm -rf $W/live/$PLUG/AppleGVAHEVCDecoder.bundle $W/snaps/$BOOT_NAME/$PLUG/AppleGVAHEVCDecoder.bundle
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' $U_MSU $MSU_NAME 400 0 0 0 >> $W/snaps.tsv
  run_engine repair --force; rc=$?
  check "update staged: repair refused (exit 8)" "[[ $rc -eq 8 && \$(blesses) -eq 0 ]] && unmounted"
  cleanup

  # a repair whose bless failed runs again: the volume then holds Apple's plug-ins restored from
  # the sealed snapshot (one missing, one incomplete) and no loose Contents, unlike the snapshot
  new_world 0
  rm -rf $W/live/$PLUG/AppleGVAHEVCDecoder.bundle $W/snaps/$BOOT_NAME/$PLUG/AppleGVAHEVCDecoder.bundle
  rm -f $W/live/$PLUG/AppleVideoDecoder.bundle/Contents/Info.plist $W/snaps/$BOOT_NAME/$PLUG/AppleVideoDecoder.bundle/Contents/Info.plist
  mkdir -p $W/live/$PLUG/Contents $W/snaps/$BOOT_NAME/$PLUG/Contents
  run_engine STUB_BLESS=fail repair --force; rc=$?
  check "repair whose bless fails: fails, the volume holds the restored plug-ins, root unchanged" "[[ $rc -ne 0 && \$(root_uuid) == $U_BOOT && -f $W/live/$PLUG/AppleGVAHEVCDecoder.bundle/Contents/Info.plist && ! -e $W/live/$PLUG/Contents ]]"
  run_engine repair --force; rc=$?
  check "the same repair then runs again and the Mac boots a repaired snapshot" "[[ $rc -eq 0 && \$(root_uuid) != $U_BOOT ]] && [[ -f $W/snaps/\$(root_name)/$PLUG/AppleGVAHEVCDecoder.bundle/Contents/Info.plist && -f $W/snaps/\$(root_name)/$PLUG/AppleVideoDecoder.bundle/Contents/Info.plist ]] && both_ours $W/snaps/\$(root_name) && unmounted"
  cleanup

  new_world 0
  run_engine STUB_DISKUTIL=norootkey install --force; rc=$?
  check "no RootTo: install succeeds and the new snapshot holds both plug-ins" "[[ $rc -eq 0 ]] && both_ours $W/snaps/\$(root_name) && ! grep -q -i 'do not restart' $W/out.txt"
  cleanup

  # plug-ins newer than the ones to install stay; --allow-older puts these in their place
  higher() { # version folder...
    local v=$1 t; shift
    for t in "$@"; do
      /usr/bin/plutil -replace CFBundleShortVersionString -string $v $t/$PLUG/AV1VCNDecoder.bundle/Contents/Info.plist
      /usr/bin/codesign -f -s - $t/$PLUG/AV1VCNDecoder.bundle 2>/dev/null
    done
  }
  shown() { /usr/bin/plutil -extract CFBundleShortVersionString raw $1/$PLUG/AV1VCNDecoder.bundle/Contents/Info.plist; }
  new_world 1
  higher 99.10.0 $W/live $W/snaps/$BOOT_NAME
  run_engine install; rc=$?
  check "newer plug-ins on the volume: install ends well, says they stay, changes nothing" "[[ $rc -eq 0 && \$(blesses) -eq 0 && \$(shown $W/live) == 99.10.0 ]] && grep -q 'kept the decoder plug-ins 99.10.0, which are newer' $W/out.txt && unmounted"
  run_engine install --allow-older --force; rc=$?
  check "newer plug-ins and --allow-older: these are put in" "[[ $rc -eq 0 && \$(blesses) -eq 1 && \$(shown $W/live) != 99.10.0 ]] && both_ours $W/snaps/\$(root_name) && unmounted"
  cleanup
  new_world 1
  higher 0.0.1 $W/live $W/snaps/$BOOT_NAME
  run_engine install --force; rc=$?
  check "older plug-ins on the volume: replaced, as always" "[[ $rc -eq 0 && \$(blesses) -eq 1 && \$(shown $W/live) != 0.0.1 ]]"
  cleanup
  new_world 1
  higher unknown $W/live $W/snaps/$BOOT_NAME
  run_engine install --force; rc=$?
  check "plug-ins whose version cannot be read: replaced, and it says so" "[[ $rc -eq 0 && \$(shown $W/live) != unknown ]] && grep -q 'AV1VCNDecoder.bundle there cannot be read; it is replaced' $W/out.txt"
  cleanup
  new_world 1
  higher 99.10.0 $W/live $W/snaps/$BOOT_NAME
  rm -rf $W/live/$PLUG/AppleGVAHEVCDecoder.bundle $W/snaps/$BOOT_NAME/$PLUG/AppleGVAHEVCDecoder.bundle
  run_engine repair --force; rc=$?
  check "repair with newer plug-ins there: Apple's come back, the newer ones stay" "[[ $rc -eq 0 && -f $W/live/$PLUG/AppleGVAHEVCDecoder.bundle/Contents/Info.plist && \$(shown $W/live) == 99.10.0 ]] && [[ \$(shown $W/snaps/\$(root_name)) == 99.10.0 ]] && grep -q 'kept the decoder plug-ins 99.10.0' $W/out.txt && unmounted"
  cleanup
fi

/bin/rm -rf -- $CACHE
print -r -- "decoders snapshot tests: $pass passed, $fail failed$( (( skipped )) && print ', install and repair skipped')"
(( fail == 0 ))
