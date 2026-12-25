#!/bin/zsh
# decoders.sh - installs, repairs or removes the decoder plug-ins (AV1 and VP9; with --legacy
# also MPEG-2, VC-1 and MPEG-4; with --jpeg also JPEG) in the system folder
# /System/Library/Video/Plug-Ins, and checks
# whether this Mac is ready for them.
#
#   install/decoders.sh check [--json]           run the checks; changes nothing, no sudo needed
#   sudo install/decoders.sh install [--force]   copy both plug-ins into the system volume
#   sudo install/decoders.sh repair [--force]    put back every Apple plug-in missing from the
#                                                system folder, then install both plug-ins
#   sudo install/decoders.sh uninstall           remove every decoder plug-in of ours
#   sudo install/decoders.sh uninstall --sealed  boot Apple's own sealed snapshot of this macOS
#                                                again instead; the system volume is not changed
#   install/decoders.sh --help
#
# Options:
#   --force         install on a macOS build that is not in install/validated-builds.json.
#                   The video driver of that build was not checked, and a wrong message to
#                   it can hang the GPU.
#   --allow-older   with install and repair: put these plug-ins in also when the ones installed
#                   are newer. Without it the newer ones stay.
#   --bundles DIR   take the plug-ins from DIR instead of decode/build
#   --legacy        with check, install and repair: the MPEG-2, VC-1 and MPEG-4 plug-ins
#                   too (the same as VCNVT_LEGACY_DECODERS=1). Off by default: they have
#                   not run through VideoToolbox on a GPU yet. Without it, install and
#                   repair take off the three if an earlier install with --legacy left
#                   them, and check reports them. uninstall always removes them with the
#                   other two.
#   --jpeg          with check, install and repair: the JPEG and Motion JPEG plug-in too (the
#                   same as VCNVT_JPEG_DECODER=1). It decodes through the VCNJpeg kext
#                   (install/jpeg.sh), which must be installed as well. Without it, install
#                   and repair take it off if an earlier install with --jpeg left it, and
#                   check reports it. uninstall always removes it.
#   --json          with check: print the result as one JSON object (for a front end)
#   --sealed        with uninstall: put the Mac back on Apple's sealed snapshot of this macOS
#                   (only when it is the build that runs, holds none of our plug-ins and has
#                   the same boot files as the snapshot the Mac boots next). For a system
#                   volume that uninstall refuses (exit status 7).
#
# install, repair and uninstall change a mounted copy of the system volume and then create a
# new boot snapshot from it. They need root, "authenticated-root" disabled, and a reboot.
# The running system keeps its plug-ins until that reboot. One thing happens at once:
# install removes a leftover copy of our plug-ins from /Library/Video/Plug-Ins.
# Before they change anything they check that the system volume is the system this Mac boots
# next, apart from our own plug-ins, and that Software Update has not set it to go back to
# another snapshot. After bless they check that the new snapshot is the one the Mac boots next
# and is a system that boots; otherwise the Mac is set back to the snapshot it was going to
# boot, and the command fails. What they do is logged to /var/log/ryzenstatus-gpu-decoders.log.
# See install/README.md.
#
# Why /System and not /Library: VideoToolbox loads plug-ins from
# /System/Library/Video/Plug-Ins without checking their signature. In /Library/Video/Plug-Ins
# it only accepts plug-ins signed by Apple.
#
# install also puts one link per plug-in in /System/Volumes/macOS/System/Library/Video/Plug-Ins,
# a folder only the decoder side of VideoToolbox reads (see ALIASDIR below): without it, apps
# that look at the encoders before they decode, such as DaVinci Resolve, do not see the
# decoders. uninstall removes the links too.
#
# Exit status: 0 done, or check passed; 1 error; 2 a blocking check failed; 3 this macOS
# build is not validated (--force overrides); 4 the system plug-in folder looks damaged
# (use repair); 5 Apple's original snapshot was not found, did not mount, is not a clean
# system of the macOS that runs, or (uninstall --sealed) does not have the same boot files as
# the snapshot the Mac boots next; 6 Apple's plug-ins could not be restored; 7 the system
# volume is not the system this Mac boots next (another macOS, or changed or set back by
# something else), it is set to go back to another snapshot, or this Mac does not boot a
# snapshot of it: nothing was changed; 8 a macOS update is staged (install and repair): nothing
# was changed; 64 wrong usage.
emulate -L zsh
setopt no_unset
# No pipe_fail here: "command | grep -q" must be true when grep finds its match and stops
# reading early.

SELF_DIR=${0:A:h}
ROOT=${SELF_DIR:h}
source $SELF_DIR/common.zsh
BUILDS_JSON=$SELF_DIR/validated-builds.json
BUNDLES=$ROOT/decode/build

AV1=AV1VCNDecoder.bundle
VP9=VP9VCNDecoder.bundle
PLUGDIR=System/Library/Video/Plug-Ins
# the plug-in folder of the running system (only read)
LIVE=/$PLUGDIR
# where the writable system volume is mounted
MNT=/System/Volumes/Update/mnt1
# where Apple's original snapshot is mounted, read-only, during a repair: a new folder of
# root's (mktemp) each time, never a fixed name another user could create or mount on first
# (open_snapshot; / when the Mac booted that snapshot)
SEALMNT=""
# VideoToolbox ignores our plug-ins here; a copy left in it is removed by install
LIBPLUG=/Library/Video/Plug-Ins
# A second way to our plug-ins, read by the decoder side of VideoToolbox only: one link per
# plug-in, to its copy in PLUGDIR. CoreMedia keeps one list per plug-in folder, made with the
# rules of the first part of the process that reads the folder. The encoder side reads
# /System/Library/Video/Plug-Ins too, demanding Apple's signature, so an app that looks at
# the encoders before it decodes (DaVinci Resolve does at launch) loses every decoder of ours
# until it quits. The decoder side reads this folder without a signature check (Sequoia and
# Tahoe; Sonoma demands Apple's signature in every folder) and the encoder side never reads it.
ALIASDIR=System/Volumes/macOS/System/Library/Video/Plug-Ins
LIVE_ALIAS=/$ALIASDIR

show_help() { help_of "$SELF_DIR/decoders.sh"; }
usage_error() {
  print -r -u2 -- "decoders.sh: $1"
  print -r -u2 -- "usage: decoders.sh {check [--json] | install [--force] [--allow-older] | repair [--force] [--allow-older] | uninstall [--sealed]} [--bundles DIR] [--legacy] [--jpeg]"
  exit 64
}

CMD=${1:-}
(( $# )) && shift
FORCE=0
JSON=0
SEALED=0
while (( $# )); do
  case $1 in
    --force) FORCE=1 ;;
    --allow-older) ALLOW_OLDER=1 ;;
    --json) JSON=1 ;;
    --sealed) SEALED=1 ;;
    --bundles)
      (( $# >= 2 )) && [[ -n $2 ]] || usage_error "--bundles needs a folder"
      BUNDLES=${2:A}
      shift ;;
    --legacy) export VCNVT_LEGACY_DECODERS=1 ;;
    --jpeg) export VCNVT_JPEG_DECODER=1 ;;
    -h|--help) show_help; exit 0 ;;
    *) usage_error "unknown option '$1'" ;;
  esac
  shift
done
# The plug-ins this run installs and checks; uninstall takes off all of ALL.
WANT=($AV1 $VP9)
legacy_on && WANT+=($LEGACY_BUNDLES)
jpeg_on && WANT+=($JPEG_BUNDLE)
ALL=($AV1 $VP9 $LEGACY_BUNDLES $JPEG_BUNDLE)
all_built() { local b; for b in $WANT; do [[ -d $BUNDLES/$b ]] || return 1; done; }
# The MPEG-2, VC-1 and MPEG-4 plug-ins in a plug-in folder when this run leaves them out (no
# --legacy): an earlier install with --legacy put them there. One name per line.
stale_legacy() { # folder
  legacy_on && return 0
  local b
  for b in $LEGACY_BUNDLES; do [[ -e $1/$b || -L $1/$b ]] && print -r -- $b; done
  return 0
}
# The JPEG plug-in in a plug-in folder when this run leaves it out (no --jpeg).
stale_jpeg() { # folder
  jpeg_on && return 0
  [[ -e $1/$JPEG_BUNDLE || -L $1/$JPEG_BUNDLE ]] && print -r -- $JPEG_BUNDLE
  return 0
}
# The plug-ins of this run that run now (in LIVE) without their link in the running system's
# folder of links (LIVE_ALIAS), one name per line. Nothing when the links are not looked at.
missing_aliases() {
  [[ -n $LIVE_ALIAS ]] || return 0
  local b
  for b in $WANT; do
    [[ -d $LIVE/$b ]] || continue
    [[ -L $LIVE_ALIAS/$b && $(readlink "$LIVE_ALIAS/$b") == /$PLUGDIR/$b ]] || print -r -- $b
  done
  return 0
}
[[ $JSON -eq 1 && $CMD != check ]] && usage_error "--json goes with check only"
[[ $FORCE -eq 1 && $CMD != install && $CMD != repair ]] && usage_error "--force goes with install and repair only"
[[ $ALLOW_OLDER -eq 1 && $CMD != install && $CMD != repair ]] && usage_error "--allow-older goes with install and repair only"
[[ $SEALED -eq 1 && $CMD != uninstall ]] && usage_error "--sealed goes with uninstall only"
# VCNVT_FAKE_RECORDS and VCNVT_FAKE_LIVE are for testing only (tests/loader_install.sh), and
# like VCNVT_FAKE_BUILD they count for check only, which changes nothing: a folder of the
# user's for the install record (common.zsh), and a folder that stands in for the plug-ins
# of the running system. VCNVT_FAKE_LIVE_ALIAS stands in for its folder of links; with a
# stand-in for the plug-ins and none for the links, the links are not looked at.
if [[ $CMD == check ]]; then
  RECORD_FAKE_OK=1
  if [[ -n ${VCNVT_FAKE_LIVE:-} ]]; then
    LIVE=${VCNVT_FAKE_LIVE:A}
    LIVE_ALIAS=""
    [[ -n ${VCNVT_FAKE_LIVE_ALIAS:-} ]] && LIVE_ALIAS=${VCNVT_FAKE_LIVE_ALIAS:A}
  fi
fi
# the snapshot the Mac booted is mounted here (read-only)
ROOTFS=/
# what install, repair and uninstall did (note), so that a boot snapshot that does not boot
# can be traced afterwards
LOG=/var/log/ryzenstatus-gpu-decoders.log
# where snapshots are mounted read-only to be looked at, each in a new folder of root's
SNAPTMP=/private/var/tmp
# VCNVT_TEST_BIN, VCNVT_TEST_MNT and VCNVT_TEST_ROOT are for testing only
# (tests/decoders_snapshot.sh): stand-ins for diskutil, mount, mount_apfs, umount, bless,
# csrutil and chown put in front of the system's tools, a folder for the system volume's mount
# and one for the snapshot the Mac booted (/). Only a process that is not root takes them: a
# root run always uses the system's own tools and folders, so they can never get past a
# refusal or reach the real volume, and without root nothing on it can change anyway.
VCNVT_TESTING=0
if [[ -n ${VCNVT_TEST_BIN:-} && -n ${VCNVT_TEST_MNT:-} && -n ${VCNVT_TEST_ROOT:-} && $EUID -ne 0 ]]; then
  VCNVT_TESTING=1
  PATH=${VCNVT_TEST_BIN:a}:$PATH
  MNT=${VCNVT_TEST_MNT:a}
  ROOTFS=${VCNVT_TEST_ROOT:a}
  LIVE=$ROOTFS/$PLUGDIR
  LIBPLUG=$ROOTFS/Library/Video/Plug-Ins
  LOG=$MNT.log
  SNAPTMP=${MNT:h}
  RECORD_FAKE_OK=1
fi

# ---- small helpers -------------------------------------------------------------------------
plx() { /usr/bin/plutil -extract "$1" raw -o - "$BUILDS_JSON" 2>/dev/null; }

macos_product() { /usr/bin/sw_vers -productVersion 2>/dev/null; }
# VCNVT_FAKE_BUILD is for testing only: it makes 'check' see another macOS build. It is
# ignored by every command that changes the system, so it can never get past a refusal.
macos_build() {
  if [[ $CMD == check && -n ${VCNVT_FAKE_BUILD:-} ]]; then
    print -r -- "$VCNVT_FAKE_BUILD"
  else
    /usr/bin/sw_vers -buildVersion 2>/dev/null
  fi
}
macos_major()   { macos_product | cut -d. -f1; }

# ---- what lets the plug-ins into Safari's media processes ----------------------------------
# boot_args, amfi_off, amfipass_on, loader_prop, kext_lists and lv_accepts are in common.zsh.
# adhoc | signed | none
sig_kind() { # bundle
  local d=$(codesign -dvv "$1" 2>&1)
  if print -r -- "$d" | grep -q '^Signature=adhoc'; then print adhoc
  elif print -r -- "$d" | grep -q '^Authority='; then print signed
  else print none
  fi
}
sig_authority() { codesign -dvv "$1" 2>&1 | sed -n 's/^Authority=//p' | tail -1; }
# True when the EFI/OC folder holds a VCNVTLoader.kext that lists both plug-ins, enabled
# after an enabled Lilu in config.plist: that kext starts working at the next boot.
loader_in() { # EFI/OC folder
  local oc=$1 cfg=$1/config.plist out i bp
  [[ -f $cfg && -d $oc/Kexts/VCNVTLoader.kext ]] || return 1
  local b
  for b in $WANT; do kext_lists "$oc/Kexts/VCNVTLoader.kext" "$BUNDLES/$b" || return 1; done
  if [[ -x $ROOT/decode/build/kextentry ]]; then
    out=$("$ROOT/decode/build/kextentry" VCNVTLoader check "$cfg" 2>/dev/null) || return 1
    [[ $out == *"Lilu.kext enabled;"* && ${out##*$'\n'} == *", enabled, after Lilu, settings as expected" ]]
    return
  fi
  i=0
  while bp=$(/usr/bin/plutil -extract "Kernel.Add.$i.BundlePath" raw -o - "$cfg" 2>/dev/null); do
    if [[ $bp == VCNVTLoader.kext ]]; then
      [[ $(/usr/bin/plutil -extract "Kernel.Add.$i.Enabled" raw -o - "$cfg" 2>/dev/null) == true ]]
      return
    fi
    i=$((i + 1))
  done
  return 1
}
# An OpenCore EFI with such a kext: prints where. The mounted ones are looked at first. As
# root the others are looked at too, mounted read-only and unmounted again, because
# 'loader.sh install' unmounts the partition it used and then sends the user here.
pending_loader() {
  local oc id mp found
  for oc in /Volumes/*/EFI/OC(N); do
    loader_in "$oc" && { print -r -- "$oc"; return 0; }
  done
  (( EUID == 0 )) || return 1
  for id in $(efi_ids); do
    [[ $(efi_field $id Mounted) == Yes ]] && continue
    /usr/sbin/diskutil mount readOnly $id >/dev/null 2>&1 || continue
    mp=$(efi_field $id 'Mount Point')
    found=1
    [[ -n $mp ]] && loader_in "$mp/EFI/OC" && found=0
    /usr/sbin/diskutil unmount $id >/dev/null 2>&1 || { sleep 2; /usr/sbin/diskutil unmount $id >/dev/null 2>&1; }
    (( found == 0 )) && { print -r -- "EFI/OC on $id"; return 0; }
  done
  return 1
}
# Does macOS accept both plug-ins right now? Sets PROBE_WHY to the kernel's reason when it
PROBE=$ROOT/decode/build/lvprobe
probe_accepts() {
  local -a exes=() b
  for b in $WANT; do exes+=("$(plugin_exe $BUNDLES $b)"); done
  lv_accepts "$PROBE" "${exes[@]}"
}
authroot_disabled() { csrutil authenticated-root status 2>/dev/null | grep -qi disabled; }

# every graphics card of this Mac, one name per line
gpu_models() { displays_report | awk -F': ' '/Chipset Model/{print $2}'; }
# The AMD cards Apple's own driver matches with no help, as "model (0x73ff)": every device ID
# in the IOPCIMatch lists of AMDRadeonX6000.kext on disk (NootRX widens them only in memory).
# VCNVT_X6000_PLIST stands in for that Info.plist in a test (tests/nootrx_warning.sh).
native_amd_cards() {
  local plist=${VCNVT_X6000_PLIST:-/System/Library/Extensions/AMDRadeonX6000.kext/Contents/Info.plist}
  local ids=${(L)"$(/usr/bin/plutil -convert json -o - "$plist" 2>/dev/null | grep -o '"IOPCIMatch":"[^"]*"')"}
  [[ -n $ids ]] || return 0
  local model id
  displays_report | awk -F': ' '/Chipset Model/{m=$2} /Vendor: AMD/{a=1} /Device ID/{if (a) print m"\t"$2; a=0}' |
  while IFS=$'\t' read -r model id; do
    id=${(L)id}
    [[ $id =~ '^0x[0-9a-f]{4}$' && $ids == *${id}1002* ]] && print -r -- "$model ($id)"
  done
  return 0
}

# The device mounted at a folder; prints nothing when nothing is mounted there.
mounted_device() { # folder
  mount | awk -v mp="$1" '{ i = index($0, " on " mp " ("); if (i) { print substr($0, 1, i - 1); exit } }'
}

need_root() { # command
  [[ $EUID -eq 0 || $VCNVT_TESTING -eq 1 ]] || { echo "$1 must run as root: sudo install/decoders.sh $1" >&2; exit 1; }
}

# ---- preflight -----------------------------------------------------------------------------
# Globals set by preflight():
#   CAN_INSTALL        1 = install would go ahead
#   BLOCK_OVERRIDABLE  1 = the only thing in the way is the unvalidated build (--force)
#   REPAIRABLE         1 = the only blocking failure is the damaged system folder (repair)
CAN_INSTALL=0; HARD_FAIL=0; SOFT_FAIL=1; SYS_DAMAGED=0; HARD_OTHER=0; BLOCK_OVERRIDABLE=0; REPAIRABLE=0
preflight() {
  CAN_INSTALL=1; HARD_FAIL=0; SOFT_FAIL=0; SYS_DAMAGED=0
  CHECKS=()
  CHECK_LINES=()
  # HARD_OTHER = hard failures other than a damaged Plug-Ins folder (which `repair` can fix)
  HARD_OTHER=0

  # 1. macOS in supported range (Sequoia 15 .. Tahoe 26)
  local prod=$(macos_product)
  local major=$(macos_major)
  if [[ -n "$major" && "$major" -ge 15 && "$major" -le 26 ]]; then
    add_check macos "macOS version" ok "$prod (supported: Sequoia 15 – Tahoe 26)"
  else
    add_check macos "macOS version" fail "${prod:-unknown} is outside the supported range (Sequoia 15 – Tahoe 26)"
    HARD_FAIL=1; HARD_OTHER=1
  fi

  # 2. driver build validated (hang risk if not)
  local build=$(macos_build)
  local n hit=0 name="" i=0
  n=$(plx validated)
  while [[ $i -lt ${n:-0} ]]; do
    if [[ "$(plx validated.$i.build)" == "$build" ]]; then hit=1; name=$(plx validated.$i.name); break; fi
    i=$((i + 1))
  done
  # A listed build can still be one the decoders refuse: av1 and vp9 say false there (the
  # build is in the list for the encoding fix only).
  local av1v="" vp9v=""
  if [[ $hit -eq 1 ]]; then av1v=$(plx validated.$i.av1); vp9v=$(plx validated.$i.vp9); fi
  if [[ $hit -eq 1 && $av1v == false && $vp9v == false ]]; then
    add_check driver "GPU driver validated" fail "$name ($build) is listed for the encoding fix only: the decoders refuse its video driver, so Safari would keep decoding in software. Nothing to install here."
    HARD_FAIL=1; HARD_OTHER=1
  elif [[ $hit -eq 1 && ( $av1v == false || $vp9v == false ) ]]; then
    add_check driver "GPU driver validated" warn "$name ($build): only $([[ $av1v == false ]] && print VP9 || print AV1) works with this video driver; the other plug-in stays off"
  elif [[ $hit -eq 1 ]]; then
    add_check driver "GPU driver validated" ok "$name ($build): AMD VCN driver validated"
  elif [[ -z "$n" ]]; then
    add_check driver "GPU driver validated" fail "the list of validated builds ($BUILDS_JSON) is missing or cannot be read, so build $build cannot be looked up — installing may HANG the GPU."
    SOFT_FAIL=1
  else
    add_check driver "GPU driver validated" fail "build $build is not in the validated list — installing may HANG the GPU. Validate it first, or override with --force at your own risk."
    SOFT_FAIL=1
  fi
  # The MPEG-2, VC-1 and MPEG-4 plug-ins share one list of drivers ("legacy" in the JSON).
  if legacy_on && [[ $hit -eq 1 ]]; then
    local legv=$(plx validated.$i.legacy)
    if [[ $legv == false || -z $legv ]]; then
      add_check legacy "MPEG-2, VC-1 and MPEG-4 on this driver" fail "the MPEG-2, VC-1 and MPEG-4 plug-ins refuse the video driver of $name ($build); install without --legacy"
      HARD_FAIL=1; HARD_OTHER=1
    elif [[ $legv == untested-on-gpu ]]; then
      add_check legacy "MPEG-2, VC-1 and MPEG-4 on this driver" warn "$name ($build): driver validated, but these plug-ins have not run through VideoToolbox on a GPU yet"
    else
      add_check legacy "MPEG-2, VC-1 and MPEG-4 on this driver" ok "$name ($build)"
    fi
  fi
  # The JPEG plug-in works through the VCNJpeg kext. On a build whose driver was not read
  # ("jpeg": false) the kext decides at start by the driver's own code; if it stays off,
  # VideoToolbox uses Apple's decoder.
  if jpeg_on && [[ $hit -eq 1 ]]; then
    local jpv=$(plx validated.$i.jpeg)
    if [[ $jpv == false || -z $jpv ]]; then
      add_check jpeg "JPEG on this macOS build" warn "nobody has read the video driver of $name ($build) for the VCNJpeg kext. It compares the driver's code when it starts; if it stays off, macOS decodes JPEG as before"
    elif [[ $jpv == untested-on-gpu ]]; then
      add_check jpeg "JPEG on this macOS build" warn "$name ($build): the VCNJpeg kext was checked, but this version has not decoded on a GPU yet"
    else
      add_check jpeg "JPEG on this macOS build" ok "$name ($build)"
    fi
  fi

  # 3. authenticated-root disabled (required to write the sealed system volume)
  if authroot_disabled; then
    add_check authroot "Authenticated-root disabled" ok "sealed /System can be modified"
  else
    add_check authroot "Authenticated-root disabled" fail "run 'csrutil authenticated-root disable' from Recovery first (needs OpenCore low security)"
    HARD_FAIL=1; HARD_OTHER=1
  fi

  # 4. macOS will accept the plug-ins in Safari's media processes. Looked at only when the
  #    bundles are there (check 7 reports them missing).
  local label="macOS accepts the plug-ins"
  if ! all_built; then
    :
  elif amfi_off; then
    add_check loading "$label" ok "AMFI is switched off in the boot arguments, so any plug-in loads"
  elif amfipass_on; then
    add_check loading "$label" ok "AMFIPass is running"
  elif [[ ! -x $PROBE ]]; then
    add_check loading "$label" fail "cannot ask macOS: $(pick "$PROBE is missing. Run decode/build.sh, which builds it." "$APP_DAMAGED.")"
    HARD_FAIL=1; HARD_OTHER=1
  else
    local kind=$(sig_kind "$BUNDLES/$AV1") lstate=$(loader_prop Status) oc
    probe_accepts
    case $? in
      0)
        if [[ $kind == signed ]]; then
          add_check loading "$label" ok "yes: their signature ($(sig_authority "$BUNDLES/$AV1")) is trusted on this Mac"
        elif [[ $lstate == active ]]; then
          add_check loading "$label" ok "yes: VCNVTLoader is running and lists them"
        else
          add_check loading "$label" ok "yes (asked the kernel)"
        fi ;;
      1)
        if oc=$(pending_loader); then
          add_check loading "$label" ok "after a reboot from that EFI: the VCNVTLoader.kext in $oc lists them"
        elif [[ $kind == signed ]]; then
          add_check loading "$label" fail "no: they are signed by '$(sig_authority "$BUNDLES/$AV1")', which this Mac does not trust. $(pick "Load the kext that trusts that CA, or install the unsigned build from decode/build with VCNVTLoader or AMFIPass." "Load the kext that trusts that CA, or use the loader kext (Loader kext > Install in this window) or AMFIPass.")"
          HARD_FAIL=1; HARD_OTHER=1
        elif [[ $lstate == active ]]; then
          add_check loading "$label" fail "no: VCNVTLoader is running but was built for other plug-ins. $(pick "Build both again (./build.sh), run 'sudo install/loader.sh install' and reboot. The kext and the plug-ins must come from the same build." "Update the loader first, in this window: Loader kext > Update. Then install the decoders here; if they still wait, reboot and open this window again. Install what this Mac needs does both in one go.")"
          HARD_FAIL=1; HARD_OTHER=1
        elif [[ -n $lstate ]]; then
          add_check loading "$label" fail "no: VCNVTLoader is loaded but not working ($lstate)."
          HARD_FAIL=1; HARD_OTHER=1
        else
          add_check loading "$label" fail "no: nothing on this Mac lets them into Safari (${PROBE_WHY:-refused}). $(pick "Choose one: put the loader kext on your OpenCore EFI with 'sudo install/loader.sh install' (open source, accepts only these plug-ins; see decode/loader/README.md), or load AMFIPass. Then run this again. If the kext is already on your EFI and you have not rebooted since, reboot first." "Install the loader first, in this window: Loader kext > Install (it accepts only these plug-ins), or load AMFIPass. Then install the decoders here; if they still wait, reboot and open this window again. Install what this Mac needs does both in one go.")"
          HARD_FAIL=1; HARD_OTHER=1
        fi ;;
      *)
        add_check loading "$label" fail "could not ask macOS (${PROBE_WHY:-lvprobe failed}). $(pick "Build again with decode/build.sh." "$APP_DAMAGED.")"
        HARD_FAIL=1; HARD_OTHER=1 ;;
    esac
  fi

  # 5. GPU recognized (soft). Every card is looked at: with integrated graphics the AMD
  #    card is not always the first one listed.
  local -a gpus=( ${(f)"$(gpu_models)"} )
  local g gpu=""
  for g in "${gpus[@]}"; do
    if print -rn -- "$g" | grep -qiE 'RX 68| RX 69'; then gpu=$g; break; fi
  done
  if [[ -n "$gpu" ]]; then
    add_check gpu "Supported AMD GPU" ok "$gpu"
  elif (( ${#gpus} )); then
    add_check gpu "Supported AMD GPU" warn "${(j:, :)gpus} — only Navi 21 (RX 6800/6800 XT/6900 XT/6950 XT) is known-good for VCN AV1/VP9"
  else
    add_check gpu "Supported AMD GPU" warn "could not read the GPU model"
  fi

  # 5b. NootRX (soft). It loads GPU firmware of its own (SMU, PSP, VCN) in place of Apple's,
  #     and the decoders were only ever tested with Apple's. On a card Apple's driver matches
  #     by itself it is not needed at all. A video-engine freeze reported on an RX 6600 with
  #     NootRX (December 2026) could not be reproduced on a card running Apple's firmware.
  if [[ $(loaded_kexts) == *org.ChefKiss.NootRX* ]]; then
    local -a native_cards=( ${(f)"$(native_amd_cards)"} )
    if (( ${#native_cards} )); then
      add_check nootrx "NootRX" warn "NootRX is loaded, but ${(j:, :)native_cards} is supported by Apple's driver without it. NootRX replaces the card's firmware with its own, and the decoders were not tested that way: a video freeze reported with NootRX could not be reproduced with Apple's firmware. If videos freeze the Mac, start with WhateverGreen instead of NootRX."
    else
      add_check nootrx "NootRX" warn "NootRX is loaded. It replaces the card's firmware with its own, and the decoders were not tested that way. If videos freeze the Mac, say that NootRX is loaded when you report it."
    fi
  fi

  # 6. system Plug-Ins folder intact (Apple's own decoders present, nothing loose in it).
  #    Not counted in HARD_OTHER: `repair` can fix this one.
  local -a livebundles=( "$LIVE"/*.bundle(N) )
  if [[ -e "$LIVE/Contents" || ! -d "$LIVE/AppleGVAHEVCDecoder.bundle" || ${#livebundles} -lt 5 ]]; then
    add_check sysplugins "System video plug-ins intact" fail "Apple's own video plug-ins are damaged or missing. The repair command restores them from Apple's original system snapshot."
    SYS_DAMAGED=1; HARD_FAIL=1
  else
    add_check sysplugins "System video plug-ins intact" ok "Apple's HEVC/AV1/VP9 plug-ins present"
  fi

  # 7. bundles present
  if all_built; then
    add_check bundles "Decoder bundles present" ok "${${(j: + :)WANT}//VCNDecoder.bundle/} bundles found $(pick "in $BUNDLES" "inside RyzenStatus GPU.app")"
  else
    add_check bundles "Decoder bundles present" fail "missing one of ${(j:, :)WANT} $(pick "in $BUNDLES; build them with decode/build.sh" "inside RyzenStatus GPU.app; $APP_DAMAGED")"
    HARD_FAIL=1; HARD_OTHER=1
  fi

  # 7b. the links that keep our decoders in apps that look at the encoders first (not
  #     blocking: install puts them in place). Looked at when plug-ins of ours run now.
  local -a running=( $LIVE/${^WANT}(N/) ) noalias=( ${(f)"$(missing_aliases)"} )
  local alabel="Decoders in apps that also encode"
  if [[ -n $LIVE_ALIAS ]] && (( ${#running} )); then
    look_installed
    if (( ! ${#noalias} )); then
      add_check aliases "$alabel" ok "linked from $LIVE_ALIAS, so apps that look at the encoders first (DaVinci Resolve, for one) keep them"
    elif [[ $PENDING == install ]]; then
      add_check aliases "$alabel" ok "the links are in the next boot's snapshot and count from the reboot"
    else
      add_check aliases "$alabel" warn "no link in $LIVE_ALIAS for ${(j:, :)noalias}: apps that look at the encoders first (DaVinci Resolve, for one) decode in software. $(pick "'sudo install/decoders.sh install'" "Decoder plug-ins > Update in this window") puts the links in place."
    fi
  fi

  # 8. MPEG-2, VC-1 and MPEG-4 plug-ins left by an earlier install with --legacy (not
  #    blocking: install takes them off)
  local -a stale=( ${(f)"$(stale_legacy $LIVE)"} )
  # An install of this boot without --legacy took them off the next boot's snapshot
  # already; the running system keeps them until the reboot.
  (( ${#stale} )) && look_installed
  if (( ${#stale} )) && [[ $PENDING == install ]]; then
    add_check legacy-left "MPEG-2, VC-1 and MPEG-4 left over" ok "${(j:, :)stale} still run now; the install of this boot took them off the next boot's snapshot, so they go at the reboot"
  elif (( ${#stale} )); then
    add_check legacy-left "MPEG-2, VC-1 and MPEG-4 left over" warn "${(j:, :)stale} in $LIVE, from an earlier install with --legacy. $(pick "'sudo install/decoders.sh install' without --legacy takes them off (with --legacy it keeps them)" "Installing the decoder plug-ins again in this window takes them off")."
  fi
  # 8b. the JPEG plug-in left by an earlier install with --jpeg (not blocking either)
  if [[ -n $(stale_jpeg $LIVE) ]]; then
    look_installed
    if [[ $PENDING == install ]]; then
      add_check jpeg-left "JPEG plug-in left over" ok "$JPEG_BUNDLE still runs now; the install of this boot took it off the next boot's snapshot"
    else
      add_check jpeg-left "JPEG plug-in left over" warn "$JPEG_BUNDLE in $LIVE, from an earlier install with --jpeg. $(pick "'sudo install/decoders.sh install' without --jpeg takes it off (with --jpeg it keeps it)" "Installing the decoder plug-ins again in this window takes it off")."
    fi
  fi

  # 9. no macOS update staged (not blocking here: install and repair refuse while one is, see
  #    update_staged). Software Update stages an update by setting the system volume back to
  #    a snapshot at boot, which deletes the boot snapshot an install or removal made.
  local sysvol
  sysvol=$(system_volume 2>/dev/null)
  if [[ -n $sysvol ]] && update_staged "$sysvol"; then
    add_check swupdate "No macOS update staged" warn "Software Update has staged a macOS update: at the next boot it sets the system volume back to Apple's snapshot, which undoes an install or removal of the decoders, so install and repair refuse while it is there. Turn off automatic download of macOS updates and restart first."
  elif auto_download_on; then
    add_check swupdate "No macOS update staged" warn "Automatic download of macOS updates is on: Software Update can stage an update, and at the next boot that sets the system volume back to Apple's snapshot and undoes an install. Turn off 'Download new updates when available' in System Settings > General > Software Update > Automatic Updates."
  else
    add_check swupdate "No macOS update staged" ok "no update staged, and automatic download of macOS updates is off"
  fi

  BLOCK_OVERRIDABLE=0
  if [[ $HARD_FAIL -eq 1 ]]; then CAN_INSTALL=0
  elif [[ $SOFT_FAIL -eq 1 ]]; then CAN_INSTALL=0; BLOCK_OVERRIDABLE=1
  fi
  # repairable: the damaged Plug-Ins folder is the only hard blocker
  REPAIRABLE=0
  [[ $SYS_DAMAGED -eq 1 && $HARD_OTHER -eq 0 ]] && REPAIRABLE=1
  return 0
}


# The version of a decoder plug-in in a plug-in folder that is newer than the one to install,
# or nothing. One is enough for all of them to stay: they are built together, and the loader
# kext lists them together.
newer_decoders() { # folder
  local b v
  for b in $WANT; do
    [[ -d $1/$b ]] || continue
    v=$(kext_file_version "$1/$b")
    version_newer "$v" "$(kext_file_version "$BUNDLES/$b")" && { print -r -- $v; return 0; }
  done
  return 0
}
# none | current | newer | outdated | unknown  — what is in /System/Library/Video/Plug-Ins
# right now, against the plug-ins to install (newer: they stay; unknown: none built to
# compare with)
installed_state() {
  local any=0 same=1 b live
  for b in $WANT; do
    if [[ -d "$LIVE/$b" ]]; then
      any=1
      live=$(cdhash_of "$LIVE/$b")
      [[ -n $live && $live == "$(cdhash_of "$BUNDLES/$b")" ]] || same=0
    else
      same=0
    fi
  done
  # left over from an install with --legacy, which this one would take off
  [[ -n $(stale_legacy "$LIVE") || -n $(stale_jpeg "$LIVE") ]] && { any=1; same=0; }
  # installed before the folder of links existed: an install puts the links in place
  [[ -n $(missing_aliases) ]] && same=0
  if [[ $any -eq 0 ]]; then echo none
  elif ! all_built; then echo unknown
  elif [[ $same -eq 1 ]]; then echo current
  elif [[ -n $(newer_decoders "$LIVE") ]]; then echo newer
  else echo outdated
  fi
}

# ---- the record of an install --------------------------------------------------------------
# install, repair and uninstall change the system volume and bless a new boot snapshot, but
# the running system keeps the plug-ins it started with until the reboot, and those are what
# installed_state looks at. So that a check in the same boot does not offer again the update
# just installed, or call installed the plug-ins just removed, each of them writes a record
# once the snapshot is blessed (record_put in common.zsh):
#   /Library/Application Support/RyzenStatus GPU/installed-decoders.txt
# owned by root, mode 644, one "key=value" per line: boot (kern.bootsessionuuid of the boot
# the change ran in), action (install or remove), av1 and vp9 (the cdhashes put in place;
# empty for remove), and legacy (the cdhashes of the MPEG-2, VC-1 and MPEG-4 plug-ins put in
# place, comma-separated, empty without --legacy) and jpeg (the cdhash of the JPEG plug-in, empty
# without --jpeg). A check takes it only from the same boot
# session, and an install only when the cdhashes are the plug-ins to install now.
DEC_RECORD=decoders
legacy_hashes() { # folder
  local -a h=() b
  if legacy_on; then for b in $LEGACY_BUNDLES; do h+=("$(cdhash_of "$1/$b")"); done; fi
  print -r -- "${(j:,:)h}"
}
jpeg_hash() { # folder
  jpeg_on && cdhash_of "$1/$JPEG_BUNDLE"
  return 0
}
dec_record_write() { # install | remove
  local av1="" vp9="" legacy="" jpeg=""
  if [[ $1 == install ]]; then
    av1=$(cdhash_of "$MNT/$PLUGDIR/$AV1")
    vp9=$(cdhash_of "$MNT/$PLUGDIR/$VP9")
    legacy=$(legacy_hashes "$MNT/$PLUGDIR")
    jpeg=$(jpeg_hash "$MNT/$PLUGDIR")
  fi
  # a record that cannot be written must not leave an older one saying something else
  record_put $DEC_RECORD "boot=$(boot_session)" "action=$1" "av1=$av1" "vp9=$vp9" "legacy=$legacy" "jpeg=$jpeg" || record_drop $DEC_RECORD
  return 0
}

# Sets INSTALLED (installed_state) and PENDING, what the record of this boot says waits for
# the reboot: install (these plug-ins are in the next boot's snapshot, other ones or none
# run now), remove (they are gone from it, and still run now) or none. Looked at once.
INSTALLED=""
PENDING=none
look_installed() {
  [[ -n $INSTALLED ]] && return 0
  INSTALLED=$(installed_state)
  PENDING=none
  local file line boot="" action="" av1="" vp9="" legacy="" jpeg=""
  local now=$(boot_session)
  file=$(record_file $DEC_RECORD) || return 0
  while IFS= read -r line; do
    case $line in
      boot=*)   boot=${line#*=} ;;
      action=*) action=${line#*=} ;;
      av1=*)    av1=${line#*=} ;;
      vp9=*)    vp9=${line#*=} ;;
      legacy=*) legacy=${line#*=} ;;
      jpeg=*)   jpeg=${line#*=} ;;
    esac
  done < "$file"
  [[ -n $now && $boot == $now ]] || return 0
  case $action in
    install)
      [[ $INSTALLED != current && -n $av1 && -n $vp9 &&
         $av1 == "$(cdhash_of "$BUNDLES/$AV1")" && $vp9 == "$(cdhash_of "$BUNDLES/$VP9")" &&
         $legacy == "$(legacy_hashes "$BUNDLES")" && $jpeg == "$(jpeg_hash "$BUNDLES")" ]] && PENDING=install ;;
    remove)
      [[ $INSTALLED != none ]] && PENDING=remove ;;
  esac
  return 0
}

emit_check_json() {
  local can=$1 ovr=$2
  look_installed
  print -rn -- "{\"canInstall\":$([[ $can -eq 1 ]] && echo true || echo false),"
  print -rn -- "\"installed\":\"$INSTALLED\","
  print -rn -- "\"pending\":\"$PENDING\","
  print -rn -- "\"overridable\":$([[ $ovr -eq 1 ]] && echo true || echo false),"
  print -rn -- "\"repairable\":$([[ $REPAIRABLE -eq 1 ]] && echo true || echo false),"
  print -rn -- "\"validated\":$([[ $SOFT_FAIL -eq 0 ]] && echo true || echo false),"
  print -rn -- "\"macos\":\"$(jesc "$(macos_product) ($(macos_build))")\","
  print -rn -- "\"checks\":["
  local first=1 c
  for c in "${CHECKS[@]}"; do
    [[ $first -eq 1 ]] || print -rn -- ","
    print -rn -- "$c"; first=0
  done
  print -r -- "]}"
}

emit_check_text() {
  look_installed
  print -r -- "macOS $(macos_product) ($(macos_build))"
  print -r -- "Plug-ins to install: $BUNDLES"
  print -rl -- "${CHECK_LINES[@]}"
  local now=""
  case $INSTALLED in
    none)     now="no decoder plug-in in $LIVE" ;;
    current)  now="both plug-ins, the same code as the ones to install" ;;
    newer)    now="plug-ins of version $(newer_decoders "$LIVE"), newer than the ones to install" ;;
    outdated) now="one or both plug-ins, not the same code as the ones to install" ;;
    unknown)  now="decoder plug-ins in $LIVE; none built in $BUNDLES to compare them with" ;;
  esac
  # the same code, only the links missing (an install made before they existed)
  if [[ $INSTALLED == outdated && -n $(missing_aliases) ]]; then
    local b same=1
    for b in $WANT; do [[ $(cdhash_of "$LIVE/$b") == "$(cdhash_of "$BUNDLES/$b")" ]] || same=0; done
    (( same )) && now="the same code as the ones to install, without their links in $LIVE_ALIAS"
  fi
  local -a stale=( ${(f)"$(stale_legacy "$LIVE")"} )
  (( ${#stale} )) && now+=", and ${(j:, :)stale} from an earlier install with --legacy"
  [[ -n $(stale_jpeg "$LIVE") ]] && now+=", and $JPEG_BUNDLE from an earlier install with --jpeg"
  case $PENDING in
    install) now+="; the new ones are in the next boot's snapshot and load at the next boot" ;;
    remove)  now+="; they are gone from the next boot's snapshot and stop at the next boot" ;;
  esac
  print -r -- "Installed now: $now"
  # An install or removal of this boot waits only for the reboot. Its result starts with
  # "installed" or "removed", which check.sh reads.
  if [[ $PENDING == install ]]; then
    # A repair restores Apple's plug-ins in that snapshot, so the damage the checks see in
    # the running system is gone at the next boot too; any other FAIL is not.
    local still=""
    (( CAN_INSTALL || REPAIRABLE )) || still=" The checks marked FAIL still stand."
    print -r -- "Result: installed; they load at the next reboot.$still"
  elif [[ $PENDING == remove ]]; then
    print -r -- "Result: removed; the running system keeps them until the next reboot."
  elif [[ $INSTALLED == newer ]]; then
    # the checks are about the plug-ins to install, and there is nothing to install
    print -r -- "Result: installed. The plug-ins are version $(newer_decoders "$LIVE"), newer than this package's $(kext_file_version "$BUNDLES/$AV1"), and stay."
  elif [[ $CAN_INSTALL -eq 1 ]]; then
    case $INSTALLED in
      current)  print -r -- "Result: installed. Both plug-ins are the ones $(pick "in $BUNDLES" "in this app"); nothing to do." ;;
      outdated) print -r -- "Result: ready to update. $(pick "'sudo install/decoders.sh install' puts the plug-ins in $BUNDLES in place" "Decoder plug-ins > Update in this window puts these in place"); it needs a reboot afterwards." ;;
      *)        print -r -- "Result: ready. $(pick "'sudo install/decoders.sh install' can run" "Decoder plug-ins > Install in this window can run"); it needs a reboot afterwards." ;;
    esac
  elif [[ $BLOCK_OVERRIDABLE -eq 1 ]]; then
    print -r -- "Result: blocked, this macOS build is not validated. $(pick "--force overrides it" "Decoder plug-ins > Install anyway overrides it"), at the risk of a GPU hang."
  elif [[ $REPAIRABLE -eq 1 ]]; then
    print -r -- "Result: blocked, Apple's plug-ins are damaged. $(pick "'sudo install/decoders.sh repair'" "Decoder plug-ins > Repair in this window") can restore them."
  else
    print -r -- "Result: blocked. Fix the checks marked FAIL first."
  fi
}

emit_check() {
  if [[ $JSON -eq 1 ]]; then emit_check_json $CAN_INSTALL $BLOCK_OVERRIDABLE; else emit_check_text; fi
}

# ---- sealed-volume install ----------------------------------------------------------------
# The system volume (/dev/diskNsM) from the booted snapshot (/dev/diskNsMsK). Strict: anything
# else (e.g. a whole container /dev/diskN) is refused.
system_volume() {
  local node
  node=$(diskutil info / | awk -F': *' '/Device Node/{print $2; exit}')
  if [[ "$node" =~ '^(/dev/disk[0-9]+s[0-9]+)s[0-9]+$' ]]; then print -r -- "$match[1]"
  elif [[ "$node" =~ '^/dev/disk[0-9]+s[0-9]+$' ]]; then print -r -- "$node"
  else echo "unexpected boot device '$node'" >&2; return 1
  fi
}

# 1 once mount_system mounted the system volume itself; it is unmounted again on exit.
SYS_MOUNTED=0

mount_system() {
  local vol cur
  vol=$(system_volume) || return 1
  note "system volume $vol -> $MNT"
  mkdir -p "$MNT" || return 1
  cur=$(mounted_device "$MNT")
  if [[ -z "$cur" ]]; then
    mount -o nobrowse -t apfs "$vol" "$MNT" || return 1
    SYS_MOUNTED=1
  elif [[ "$cur" != "$vol" ]]; then
    # something else uses this folder (a macOS update in progress, for example)
    echo "$MNT already holds $cur, which is not the system volume $vol; not touching it" >&2
    return 1
  elif mount | grep -F -- "$cur on $MNT (" | grep -q 'read-only'; then
    # an earlier mount of this volume is used only when it can be written: bless would make
    # its snapshot from the volume as it is, without the change
    echo "$MNT holds $vol read-only; unmount it first (sudo umount $MNT)" >&2
    return 1
  else
    note "$MNT already held $vol (writable); it is left mounted"
  fi
  [[ -d "$MNT/System/Library/CoreServices" ]] \
    || { echo "$MNT does not look like a system volume" >&2; return 1; }
}

# Unmounts the system volume if this run mounted it. The changes are kept on the volume; only
# a blessed snapshot makes them count at the next boot.
unmount_system() {
  [[ $SYS_MOUNTED -eq 1 ]] || return 0
  umount "$MNT" 2>/dev/null || { sleep 2; umount "$MNT" 2>/dev/null; } \
    || echo "note: could not unmount $MNT (in use); it goes away at the next boot" >&2
  SYS_MOUNTED=0
}

# ---- the log ---------------------------------------------------------------------------------
# A line on the screen and in $LOG (only root can write it there), so that what install, repair
# and uninstall did to the boot snapshots can be read afterwards.
note() {
  print -r -- "$*"
  print -r -- "$(/bin/date '+%F %T') $*" >> "$LOG" 2>/dev/null
  return 0
}

# ---- snapshots of the system volume ----------------------------------------------------------
# One line per snapshot, the fields separated by tabs: uuid, name, xid, root (1: the Mac boots
# this one next, diskutil's "RootTo"), purgeable (1 or 0), revert (1: the volume goes back to
# this one at its next mount, "RevertTo"). root and revert are "-" when diskutil does not give
# the key: Tahoe's diskutil does; whether every Sequoia build does was not checked, so a missing
# key means "cannot tell" (root_known, revert_known), never "no". diskutil lists the snapshots
# of a volume that has a mount point only, so before mount_system the snapshot the Mac booted
# (/) is asked: it belongs to the same volume. plutil writes the list in its own layout, one
# element per line.
snapshot_list() { # system-volume
  local src x=""
  for src in "$1" /; do
    x=$(diskutil apfs listSnapshots -plist "$src" 2>/dev/null | /usr/bin/plutil -convert xml1 -o - - 2>/dev/null)
    [[ $x == *'<key>SnapshotUUID</key>'* ]] && break
    x=""
  done
  [[ -n $x ]] || return 1
  print -r -- "$x" | awk '
    function val(l) {
      if (l ~ /<true\/>/) return 1
      if (l ~ /<false\/>/) return 0
      sub(/^[ \t]*<[a-z]+>/, "", l); sub(/<\/[a-z]+>[ \t]*$/, "", l)
      return l
    }
    /<dict>/ { depth++; want = 0; if (depth == 2) { u = n = x = p = ""; r = v = "-" }; next }
    /<\/dict>/ {
      if (depth == 2 && u != "") printf "%s\t%s\t%s\t%s\t%d\t%s\n", u, n, x, r, p, v
      depth--; want = 0; next
    }
    depth == 2 && /<key>/ { k = $0; gsub(/^[ \t]*<key>|<\/key>[ \t]*$/, "", k); want = 1; next }
    depth == 2 && want {
      want = 0
      if (k == "SnapshotUUID") u = val($0)
      else if (k == "SnapshotName") n = val($0)
      else if (k == "SnapshotXID") x = val($0)
      else if (k == "RootTo") r = val($0)
      else if (k == "Purgeable") p = val($0)
      else if (k == "RevertTo") v = val($0)
    }'
}
# the uuid of the snapshot the Mac boots next, or nothing (none, or root_known fails)
root_snapshot() { snapshot_list "$1" | awk -F'\t' '$4 == "1" { print $1; exit }'; }
# the uuid of the snapshot the volume goes back to at its next mount, or nothing
revert_snapshot() { snapshot_list "$1" | awk -F'\t' '$6 == "1" { print $1; exit }'; }
# true when diskutil says which snapshot the Mac boots next (it gives RootTo)
root_known() { snapshot_list "$1" | awk -F'\t' '$4 != "-" { f = 1 } END { exit !f }'; }
# true when diskutil says which snapshot the volume goes back to (it gives RevertTo)
revert_known() { snapshot_list "$1" | awk -F'\t' '$6 != "-" { f = 1 } END { exit !f }'; }
snapshot_name() { snapshot_list "$1" | awk -F'\t' -v u="$2" '$1 == u { print $2; exit }'; }
# the uuid of the snapshot / is mounted from
booted_snapshot() { diskutil info / 2>/dev/null | awk -F': *' '/APFS Snapshot UUID/ { print $2; exit }'; }
# The snapshots on one line, for the log.
snapshot_summary() { # system-volume
  snapshot_list "$1" | awk -F'\t' '{ printf "%s%s (xid %s%s%s); ", $2, ($4 == "1" ? " ROOT" : ""), $3, ($5 == 1 ? ", purgeable" : ""), ($6 == "1" ? ", revert" : "") }'
}

# com.apple.MobileSoftwareUpdate, the part of Software Update that stages a macOS update (its
# snapshot is com.apple.os.update-MSUPrepareUpdate), unmounts the system volume a few seconds
# after boot and sets it back to a snapshot, deleting every snapshot newer than that one: the
# boot snapshot an install or removal made is among them, and the Mac then boots Apple's own
# system as if nothing had been done (kernel log on Izzy's Mac, 2026-11-26: "volume will revert
# to snapshot com.apple.os.update-...", then the newer snapshots freed). The snapshot it goes
# back to is the one marked RevertTo.
update_staged() { # system-volume
  snapshot_list "$1" | awk -F'\t' '$2 == "com.apple.os.update-MSUPrepareUpdate" { f = 1 } END { exit !f }'
}
auto_download_on() {
  [[ $(defaults read /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload 2>/dev/null) == 1 ]]
}
UPDATE_ADVICE="Turn off the automatic download of macOS updates, then restart; Software Update drops the
update it staged when it is turned off:
  sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
  sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false
  sudo softwareupdate --schedule off
Then run this again."

# The first line in the log of a run that may change the system: the command and what the Mac
# booted.
note_start() {
  note "decoders.sh $CMD$([[ $SEALED -eq 1 ]] && print -n ' --sealed')$([[ $FORCE -eq 1 ]] && print -n ' --force'): macOS $(macos_product) ($(macos_build)), booted snapshot $(booted_snapshot)"
}

# How to take the decoders off without changing the system volume (uninstall --sealed).
sealed_hint() {
  if [[ -n ${GPU_APP_ROOT:-} ]]; then
    print -rn -- "sudo /bin/zsh '$GPU_APP_ROOT/install/decoders.sh' uninstall --sealed"
  else
    print -rn -- "sudo /bin/zsh '$SELF_DIR/decoders.sh' uninstall --sealed"
  fi
}

# Prints a folder that shows the snapshot read-only. The snapshot the Mac booted is already
# mounted at / and APFS refuses to mount the same snapshot a second time (mount_apfs: "Resource
# busy", status 75; seen on Sequoia 15.8.3 and Tahoe 26.7.3), so for that one / is printed and
# nothing is mounted. Any other is mounted in a new folder of root's (mktemp).
open_snapshot() { # system-volume uuid name
  if [[ $2 == "$(booted_snapshot)" ]]; then print -r -- "$ROOTFS"; return 0; fi
  local d
  d=$(/usr/bin/mktemp -d "$SNAPTMP/vcn-snapshot.XXXXXX") || return 1
  if ! mount_apfs -s "$3" -o rdonly,nobrowse "$1" "$d" >/dev/null 2>&1; then
    rmdir "$d" 2>/dev/null
    return 1
  fi
  print -r -- "$d"
}
close_snapshot() { # folder from open_snapshot
  [[ -n $1 && $1 != "$ROOTFS" ]] || return 0
  umount "$1" 2>/dev/null || { sleep 2; umount "$1" 2>/dev/null; }
  rmdir "$1" 2>/dev/null
  return 0
}

# The files bless --bootefi copies to the Preboot volume for the next boot, as one hash:
# boot.efi and the boot kernel collection (their contents), and the names and sizes of all the
# kernel collections. Two snapshots with the same hash can swap boot files safely.
boot_files() { # root of a mounted system volume
  local out
  out=$(
    cd "$1" 2>/dev/null || exit 1
    shasum -a 256 System/Library/CoreServices/boot.efi 2>/dev/null || exit 1
    shasum -a 256 System/Library/KernelCollections/BootKernelExtensions.kc 2>/dev/null
    stat -f '%N %z' System/Library/KernelCollections/*(N) 2>/dev/null
    :
  ) || return 1
  print -r -- "$out" | shasum -a 256 | awk '{ print $1 }'
}

# What the system volume holds that decides how it boots, apart from the video plug-ins, as one
# hash: the macOS version file, the boot files (boot_files) and how many extensions there are.
volume_core() { # root of a mounted system volume
  local out bf
  bf=$(boot_files "$1") || return 1
  out=$(
    cd "$1" 2>/dev/null || exit 1
    shasum -a 256 System/Library/CoreServices/SystemVersion.plist 2>/dev/null || exit 1
    print -r -- "$bf"
    ls -A System/Library/Extensions 2>/dev/null | wc -l
  ) || return 1
  print -r -- "$out" | shasum -a 256 | awk '{ print $1 }'
}

# The entries of the video plug-ins folder other than ours, one per line: name, a tab, then
# size, date, and 1 when it is a complete bundle (Contents/Info.plist) or 0. Our own plug-ins are left out on
# purpose: they are what install, repair and uninstall set, so a run that failed after changing
# them (a bless that failed) can be run again.
plugin_entries() { # root of a mounted system volume
  local e n
  for e in "$1/$PLUGDIR"/*(N); do
    n=${e:t}
    (( ${ALL[(Ie)$n]} || ${ALL[(Ie)${n%.new}]} )) && continue
    print -r -- "$n"$'\t'"$(stat -f '%z %m' "$e") $([[ -f $e/Contents/Info.plist ]] && print 1 || print 0)"
  done
  return 0
}

# What a bundle holds, as one hash: every file in it with its size, and its Info.plist. Not the
# folder dates: ditto into a folder that is already there leaves the folder's date as it was.
bundle_digest() { # folder
  [[ -d $1 ]] || return 1
  (
    cd "$1" || exit 1
    find . -type f -print0 | xargs -0 stat -f '%N %z' | LC_ALL=C sort
    shasum -a 256 Contents/Info.plist 2>/dev/null
  ) | shasum -a 256 | awk '{ print $1 }'
}

# The differences between the plug-ins folder of the system volume and that of the snapshot the
# Mac boots next that a repair makes, and only those: an Apple plug-in that the snapshot lacks or
# has incomplete, on the volume with the same files as in Apple's sealed snapshot of this macOS
# (restore_apple_plugins copied it from there, or completed it), and a loose "Contents" the
# snapshot has and the volume not (restore_apple_plugins removed it). So a repair whose bless
# failed can be run again. Prints why when another difference is found.
repair_delta_only() { # system-volume live-entries snapshot-entries
  local vol=$1 seal sd line n l r rc=0
  local -A L R
  for line in ${(f)2}; do L[${line%%$'\t'*}]=$line; done
  for line in ${(f)3}; do R[${line%%$'\t'*}]=$line; done
  seal=$(apple_snapshot "$vol")
  [[ -n $seal ]] || { print -r -- "Apple's sealed snapshot was not found to compare with"; return 1; }
  sd=$(open_snapshot "$vol" "${seal%%$'\t'*}" "${seal#*$'\t'}") || { print -r -- "Apple's sealed snapshot did not mount"; return 1; }
  if [[ $(/usr/bin/plutil -extract ProductBuildVersion raw -o - "$sd/System/Library/CoreServices/SystemVersion.plist" 2>/dev/null) != "$(macos_build)" ]]; then
    close_snapshot "$sd"
    print -r -- "Apple's sealed snapshot is not this macOS"
    return 1
  fi
  for n in ${(ou)${(k)L}} ${(ou)${(k)R}}; do
    l=${L[$n]:-} r=${R[$n]:-}
    [[ $l == "$r" ]] && continue
    [[ -z $l && $n == Contents ]] && continue
    if [[ -n $l && ( -z $r || $r == *' 0' ) && -f $MNT/$PLUGDIR/$n/Contents/Info.plist && -d $sd/$PLUGDIR/$n ]] &&
       [[ $(bundle_digest "$MNT/$PLUGDIR/$n") == "$(bundle_digest "$sd/$PLUGDIR/$n")" ]]; then
      continue
    fi
    print -r -- "$n differs: volume '${${l#*$'\t'}:-none}', snapshot '${${r#*$'\t'}:-none}'"
    rc=1
    break
  done
  close_snapshot "$sd"
  return $rc
}

# Refuses, before anything is mounted, a Mac that does not boot a snapshot of its system volume:
# diskutil info / then names no APFS snapshot. Such a Mac (authenticated root off, the volume
# blessed without a snapshot) runs the system volume itself, which cannot be mounted a second
# time for a change, and what a new boot snapshot would replace cannot be checked.
require_snapshot_boot() {
  [[ -n $(booted_snapshot) ]] && return 0
  echo "This Mac does not boot a snapshot of its system volume ('diskutil info /' names no APFS snapshot), so what a new boot snapshot would replace cannot be checked, and the volume, which is in use, cannot be mounted to be changed. Nothing was changed. decoders.sh works on a Mac that boots a snapshot, as macOS does unless it was blessed otherwise." >&2
  note "refused: this Mac does not boot a snapshot (exit 7)"
  exit 7
}

# A boot snapshot that bless makes from the system volume is the system the Mac boots next.
# It is only a system that boots when the volume still holds what the Mac boots now (or what an
# earlier run blessed for the next boot): when something set the volume back (a revert, a bless
# from Recovery, a step of a macOS update), a snapshot made from it is another system with this
# system's boot files, and the Mac does not boot (Izzy's Mac, 2026-11-26: the volume held macOS
# 26.7.3 while it ran 15.8.2). So the volume is compared with the snapshot the Mac boots next
# before anything is changed: volume_core must be equal, and the plug-ins folder equal apart
# from our plug-ins and what a repair changes (repair_delta_only). When diskutil does not say
# which snapshot boots next, the snapshot the Mac booted is taken. Sets ROOT_OURS to our
# plug-ins in that snapshot (a bundle or its link).
ROOT_OURS=()
require_volume_matches_root() { # system-volume
  local vol=$1 base name rv lv d live snap lp sp why b
  ROOT_OURS=()
  base=$(root_snapshot "$vol")
  if [[ -z $base ]]; then
    root_known "$vol" || note "diskutil does not say which snapshot this Mac boots next (no RootTo); the system volume is compared with the snapshot it booted"
    base=$(booted_snapshot)
  fi
  [[ -n $base ]] || { echo "cannot tell which snapshot this Mac boots next; not changing the system volume" >&2; return 1; }
  name=$(snapshot_name "$vol" "$base")
  [[ -n $name ]] || { echo "snapshot $base is not on $vol; not changing the system volume" >&2; return 1; }
  rv=$(revert_snapshot "$vol")
  if [[ -n $rv && $rv != "$base" ]]; then
    echo "The system volume is set to go back to snapshot $(snapshot_name "$vol" "$rv") at its next mount (Software Update does that), not to $name, the one this Mac boots next: that would delete a boot snapshot made now. Nothing was changed." >&2
    print -r -u2 -- "$UPDATE_ADVICE"
    return 1
  fi
  revert_known "$vol" || note "diskutil does not say whether the system volume is set to go back to a snapshot (no RevertTo); that is not checked"
  lv=$(/usr/bin/plutil -extract ProductBuildVersion raw -o - "$MNT/System/Library/CoreServices/SystemVersion.plist" 2>/dev/null)
  if [[ -z $lv ]]; then
    echo "cannot read the macOS version on the system volume ($MNT); not changing it" >&2
    return 1
  fi
  if [[ $lv != "$(macos_build)" ]]; then
    print -r -u2 -- "The system volume holds macOS $(/usr/bin/plutil -extract ProductUserVisibleVersion raw -o - "$MNT/System/Library/CoreServices/SystemVersion.plist" 2>/dev/null) ($lv), but this Mac runs $(macos_product) ($(macos_build)).
A boot snapshot made from it would be that other macOS with this macOS's boot files, and it
would not boot. Nothing was changed. This happens when a macOS update was written to the volume
(Software Update stages one) and the Mac then went back to the older snapshot. Either let the
update finish, or take the decoders off without changing the volume:
  $(sealed_hint)
(it sets the Mac back to Apple's own sealed snapshot of this macOS)."
    return 1
  fi
  d=$(open_snapshot "$vol" "$base" "$name") || { echo "could not mount snapshot $name to compare the system volume with it; nothing was changed" >&2; return 1; }
  live=$(volume_core "$MNT")
  snap=$(volume_core "$d")
  lp=$(plugin_entries "$MNT")
  sp=$(plugin_entries "$d")
  for b in $ALL; do [[ -e $d/$PLUGDIR/$b || -L $d/$ALIASDIR/$b ]] && ROOT_OURS+=($b); done
  close_snapshot "$d"
  why=""
  if [[ -z $live || -z $snap || $live != "$snap" ]]; then
    why="its macOS version file, boot files, kernel collections or number of extensions differ"
  elif [[ $lp != "$sp" ]] && ! why=$(repair_delta_only "$vol" "$lp" "$sp"); then
    why="Apple's video plug-ins differ (${why:-unknown})"
  else
    why=""
  fi
  if [[ -n $why ]]; then
    print -r -u2 -- "The system volume is not the system this Mac boots next (snapshot $name): $why.
A boot snapshot made from it could be another system and fail to boot, so nothing was changed.
This happens after the volume was set back to an older snapshot, or a snapshot was blessed from
Recovery. Restart and run this again; if it still refuses, take the decoders off without
changing the volume:
  $(sealed_hint)"
    return 1
  fi
  [[ $lp != "$sp" ]] && note "the system volume holds Apple plug-ins restored by a repair that the snapshot this Mac boots next lacks; they are copies of Apple's sealed snapshot of this macOS"
  note "the system volume matches $name, the snapshot this Mac boots next"
}

# Sets the Mac back to boot the snapshot it was going to boot before. bless --snapshot copies no
# boot files, so the boot files in the Preboot volume stay the ones the failed step copied, and
# they must suit that snapshot. They do: after bless --create-snapshot they are the system
# volume's, whose boot files (boot_files) equal that snapshot's (require_volume_matches_root);
# after bless --last-sealed-snapshot they are Apple's sealed snapshot's, which uninstall
# --sealed requires to equal that snapshot's before it blesses. When diskutil does not say which
# snapshot boots next, the result of bless is taken as it is: a missing key is never reported as
# a failure.
rollback_root() { # system-volume uuid
  local vol=$1 uuid=$2 known=0
  if [[ -z $uuid ]]; then
    echo "the snapshot this Mac booted before is not known, so it could not be set back. Do not restart before 'diskutil apfs listSnapshots /' shows the root snapshot you expect." >&2
    return 1
  fi
  root_known "$vol" && known=1
  (( known )) && [[ $(root_snapshot "$vol") == "$uuid" ]] && return 0
  note "setting this Mac back to boot $(snapshot_name "$vol" "$uuid") ($uuid)"
  if bless --mount "$MNT" --snapshot "$uuid" >&2; then
    if (( ! known )); then
      note "bless set this Mac back to boot $(snapshot_name "$vol" "$uuid"); diskutil does not say which snapshot boots next (no RootTo), so that could not be checked"
      return 0
    fi
    if [[ $(root_snapshot "$vol") == "$uuid" ]]; then
      note "this Mac boots $(snapshot_name "$vol" "$uuid") next again, as before"
      return 0
    fi
  fi
  echo "COULD NOT set this Mac back to snapshot $uuid. Do not restart before this works:" >&2
  echo "  sudo bless --mount $MNT --snapshot $uuid" >&2
  echo "(with the system volume $vol mounted there: sudo mount -o nobrowse -t apfs $vol $MNT)" >&2
  return 1
}

# Is the snapshot a system that boots, holding what this run meant?  want: present (the
# plug-ins of this run, none of the others of ours), absent (none of ours) or any. Its links of
# ours (ALIASDIR) must be the ones on the volume, whatever want is.
verify_snapshot() { # system-volume uuid want
  local vol=$1 uuid=$2 want=$3 name d rc=0 b v
  name=$(snapshot_name "$vol" "$uuid")
  [[ -n $name ]] || { echo "the new snapshot $uuid is not on $vol" >&2; return 1; }
  d=$(open_snapshot "$vol" "$uuid" "$name") || { echo "could not mount the new snapshot $name to check it" >&2; return 1; }
  v=$(/usr/bin/plutil -extract ProductBuildVersion raw -o - "$d/System/Library/CoreServices/SystemVersion.plist" 2>/dev/null)
  [[ $v == "$(macos_build)" ]] || { echo "the new snapshot is macOS ${v:-unknown}, not $(macos_build)" >&2; rc=1; }
  [[ -f $d/System/Library/CoreServices/boot.efi ]] || { echo "the new snapshot has no boot.efi" >&2; rc=1; }
  local -a kcs=( "$d"/System/Library/KernelCollections/*.kc(N) )
  (( ${#kcs} )) || { echo "the new snapshot has no kernel collection" >&2; rc=1; }
  local -a apple=()
  for b in "$d/$PLUGDIR"/*.bundle(N); do (( ${ALL[(Ie)${b:t}]} )) || apple+=($b); done
  [[ -d $d/$PLUGDIR/AppleGVAHEVCDecoder.bundle && ! -e $d/$PLUGDIR/Contents && ${#apple} -ge 5 ]] ||
    { echo "the new snapshot's video plug-ins folder is not Apple's (${#apple} of Apple's plug-ins)" >&2; rc=1; }
  for b in $ALL; do
    case $want in
      present)
        if (( ${WANT[(Ie)$b]} )); then
          [[ -f $d/$PLUGDIR/$b/Contents/Info.plist ]] || { echo "the new snapshot lacks $b" >&2; rc=1; }
        else
          [[ ! -e $d/$PLUGDIR/$b ]] || { echo "the new snapshot still holds $b" >&2; rc=1; }
        fi ;;
      absent)
        [[ ! -e $d/$PLUGDIR/$b ]] || { echo "the new snapshot still holds $b" >&2; rc=1; } ;;
    esac
    # the links for apps that also encode: the new snapshot has the ones the volume has
    if [[ -L $MNT/$ALIASDIR/$b ]]; then
      [[ -L $d/$ALIASDIR/$b && $(readlink "$d/$ALIASDIR/$b") == "$(readlink "$MNT/$ALIASDIR/$b")" ]] ||
        { echo "the new snapshot lacks the link $ALIASDIR/$b" >&2; rc=1; }
    elif [[ -e $d/$ALIASDIR/$b || -L $d/$ALIASDIR/$b ]]; then
      echo "the new snapshot still holds the link $ALIASDIR/$b" >&2
      rc=1
    fi
  done
  close_snapshot "$d"
  return $rc
}

# Put back every Apple plug-in missing from DST, copied from the pristine SRC (Apple's sealed
# snapshot of this same macOS build). Never overwrites or deletes an existing bundle; the only
# thing it removes is a loose "Contents" folder (what the 2026-11-06 bug left behind).
restore_apple_plugins() { # src-dir dst-dir
  local src=$1
  local dst=$2
  case "$dst" in
    */System/Library/Video/Plug-Ins) ;;
    *) echo "REFUSING to repair unexpected path: '$dst'" >&2; return 1 ;;
  esac
  local -a apple=( "$src"/*.bundle(N) )
  [[ -d "$src" && ! -e "$src/Contents" && -d "$src/AppleGVAHEVCDecoder.bundle" && ${#apple} -ge 5 ]] \
    || { echo "Apple's original snapshot does not look right (${#apple} bundles in $src); not touching anything" >&2; return 1; }
  mkdir -p "$dst" || return 1
  if [[ -e "$dst/Contents" || -L "$dst/Contents" ]]; then
    rm -rf -- "$dst/Contents" || return 1
    echo "removed loose $dst/Contents"
  fi
  local a n=0
  for a in "${apple[@]}"; do
    # complete ones are left alone; an incomplete one gets its missing files from Apple's copy
    [[ -f "$dst/${a:t}/Contents/Info.plist" ]] && continue
    ditto "$a" "$dst/${a:t}" || return 1
    echo "restored ${a:t}"
    n=$((n + 1))
  done
  for a in "${apple[@]}"; do
    [[ -f "$dst/${a:t}/Contents/Info.plist" ]] || { echo "still missing ${a:t}" >&2; return 1; }
  done
  echo "Apple plug-ins OK: ${#apple} present, $n restored"
}

# Apple's own sealed snapshot of the system volume, the one the macOS installer or an update
# leaves: its uuid and name, separated by a tab. Its name is com.apple.os.update- and 64
# hexadecimal digits; com.apple.os.update-MSUPrepareUpdate, an update being staged, is not it.
# With more than one, the newest (highest xid). snapshot_list asks / when the system volume has
# no mount point.
apple_snapshot() { # system-volume
  snapshot_list "$1" | awk -F'\t' '
    $2 ~ /^com\.apple\.os\.update-[0-9A-Fa-f]+$/ && length($2) == 84 && ($3 + 0) >= best { best = $3 + 0; out = $1 "\t" $2 }
    END { if (out != "") print out }'
}

# Refuse to delete anything that is not exactly one of our bundle paths. This is the guard
# that would have caught the 2026-11-06 bug (an empty name turned `rm -rf $dest` into
# `rm -rf .../Video/Plug-Ins`, wiping Apple's plug-ins).
safe_rm_bundle() { # path
  local p=$1
  case "$p" in
    */Video/Plug-Ins/AV1VCNDecoder.bundle|*/Video/Plug-Ins/VP9VCNDecoder.bundle) ;;
    */Video/Plug-Ins/AV1VCNDecoder.bundle.new|*/Video/Plug-Ins/VP9VCNDecoder.bundle.new) ;;
    */Video/Plug-Ins/MPEG2VCNDecoder.bundle|*/Video/Plug-Ins/VC1VCNDecoder.bundle) ;;
    */Video/Plug-Ins/MPEG4VCNDecoder.bundle) ;;
    */Video/Plug-Ins/MPEG2VCNDecoder.bundle.new|*/Video/Plug-Ins/VC1VCNDecoder.bundle.new) ;;
    */Video/Plug-Ins/MPEG4VCNDecoder.bundle.new) ;;
    */Video/Plug-Ins/JPEGVCNDecoder.bundle|*/Video/Plug-Ins/JPEGVCNDecoder.bundle.new) ;;
    *) echo "REFUSING to delete unexpected path: '$p'" >&2; return 1 ;;
  esac
  rm -rf -- "$p"
}

# A plug-in about to be installed must be complete and signed. Without a signature both
# cdhashes would be empty, and the comparison after the copy would pass on anything.
source_ok() { # src-bundle-dir
  [[ -f "$1/Contents/Info.plist" && -n "$(cdhash_of "$1")" ]] \
    || { echo "$1 is incomplete or not signed; $(pick "build it again with decode/build.sh" "$APP_DAMAGED")" >&2; return 1; }
}

install_one() { # src-bundle-dir  name
  # NOTE: one assignment per line. In zsh `local a=$1 b=$2 c=$b` expands the whole line before
  # assigning, so $b is still empty when c is built.
  local src=$1
  local name=$2
  (( ${ALL[(Ie)$name]} )) && [[ -n $name ]] || { echo "bad bundle name '$name'" >&2; return 1; }
  local dest="$MNT/$PLUGDIR/$name"
  [[ -d "$src" ]] || { echo "missing $src" >&2; return 1; }
  source_ok "$src" || return 1
  local want
  want=$(cdhash_of "$src")
  # The new copy is made and checked next to the old one, under another name, and only then
  # takes its place: a copy that fails half way leaves the installed plug-in as it was.
  local new="$dest.new"
  safe_rm_bundle "$new" || return 1
  ditto "$src" "$new" || { safe_rm_bundle "$new"; return 1; }
  local d
  for d in "$new"/Contents/MacOS/*.dSYM(N); do rm -rf -- "$d"; done
  # a downloaded copy is quarantined and ditto would carry that onto the system copy
  # (-s: a link inside the bundle loses the attribute itself, its target is left alone)
  xattr -drs com.apple.quarantine "$new" 2>/dev/null
  chown -R root:wheel "$new" && chmod -R go-w "$new" || { safe_rm_bundle "$new"; return 1; }
  [[ -n "$want" && -f "$new/Contents/Info.plist" && "$(cdhash_of "$new")" == "$want" ]] \
    || { echo "verification failed for $new" >&2; safe_rm_bundle "$new"; return 1; }
  safe_rm_bundle "$dest" || { safe_rm_bundle "$new"; return 1; }
  mv "$new" "$dest" || { echo "could not move $new to $dest" >&2; return 1; }
  # verify it landed where VideoToolbox looks
  [[ -f "$dest/Contents/Info.plist" && "$(cdhash_of "$dest")" == "$want" ]] \
    || { echo "verification failed for $dest" >&2; return 1; }
  # the /Library copy is ignored by VideoToolbox (signature check); drop it to avoid confusion
  [[ -e "$LIBPLUG/$name" ]] && safe_rm_bundle "$LIBPLUG/$name"
  echo "installed $dest"
}

# Without --legacy: takes off the MPEG-2, VC-1 and MPEG-4 plug-ins an earlier install with
# --legacy left on the system volume (and a copy in /Library), so that only the plug-ins of
# this install stay. With --legacy it does nothing.
drop_stale_legacy() {
  legacy_on && return 0
  local b d
  for b in $LEGACY_BUNDLES; do
    for d in "$MNT/$PLUGDIR/$b" "$MNT/$PLUGDIR/$b.new"; do
      [[ -e $d || -L $d ]] || continue
      safe_rm_bundle "$d" || return 1
      echo "removed $d (an earlier install with --legacy put it there)"
    done
    if [[ -e $LIBPLUG/$b || -L $LIBPLUG/$b ]]; then safe_rm_bundle "$LIBPLUG/$b" || return 1; fi
  done
  return 0
}
# The same for the JPEG plug-in without --jpeg.
drop_stale_jpeg() {
  jpeg_on && return 0
  local d b=$JPEG_BUNDLE
  for d in "$MNT/$PLUGDIR/$b" "$MNT/$PLUGDIR/$b.new"; do
    [[ -e $d || -L $d ]] || continue
    safe_rm_bundle "$d" || return 1
    echo "removed $d (an earlier install with --jpeg put it there)"
  done
  if [[ -e $LIBPLUG/$b || -L $LIBPLUG/$b ]]; then safe_rm_bundle "$LIBPLUG/$b" || return 1; fi
  return 0
}

# ---- the folder of links (ALIASDIR) ----------------------------------------------------------
# Each folder on the way to it must be missing, empty or hold only the next one, and the
# folder itself only links of ours. If macOS ever puts something of its own in
# /System/Volumes/macOS, the links are left out rather than mixed with it.
alias_room() {
  local d=$MNT/System/Volumes n i
  local -a levels=(macOS System Library Video Plug-Ins) inside
  for (( i = 1; i <= ${#levels}; i++ )); do
    d=$d/$levels[i]
    [[ -e $d || -L $d ]] || return 0
    [[ -d $d && ! -L $d ]] || return 1
    inside=( $d/*(DN:t) )
    if (( i < ${#levels} )); then
      (( ${#inside} == 0 )) || [[ ${#inside} -eq 1 && $inside[1] == $levels[i+1] ]] || return 1
    else
      for n in $inside; do (( ${ALL[(Ie)$n]} )) && [[ -L $d/$n ]] || return 1; done
    fi
  done
  return 0
}

# Deletes one link of ours in the folder of links, and nothing else.
safe_rm_alias() { # path
  local p=$1
  [[ ${p:h} == */$ALIASDIR && -n ${p:t} ]] && (( ${ALL[(Ie)${p:t}]} )) \
    || { echo "REFUSING to delete unexpected path: '$p'" >&2; return 1; }
  if [[ -L $p ]]; then rm -f -- "$p"
  elif [[ -e $p ]]; then echo "REFUSING to delete $p: it is not a link" >&2; return 1
  fi
}

# One link per plug-in of this run, to its copy in the system folder, and no link of ours
# for the plug-ins it leaves out.
link_aliases() {
  local dir=$MNT/$ALIASDIR b
  if ! alias_room; then
    echo "note: $MNT/System/Volumes/macOS holds something that is not ours; no links made, so apps that look at the encoders first (DaVinci Resolve, for one) decode in software" >&2
    return 0
  fi
  ( umask 022; mkdir -p "$dir" ) || return 1
  for b in $ALL; do
    if (( ${WANT[(Ie)$b]} )); then
      [[ -L $dir/$b && $(readlink "$dir/$b") == /$PLUGDIR/$b ]] && continue
      safe_rm_alias "$dir/$b" || return 1
      ln -s "/$PLUGDIR/$b" "$dir/$b" || return 1
      [[ $(readlink "$dir/$b") == /$PLUGDIR/$b ]] || { echo "could not link $dir/$b" >&2; return 1; }
      echo "linked $dir/$b"
    elif [[ -e $dir/$b || -L $dir/$b ]]; then
      safe_rm_alias "$dir/$b" || return 1
      echo "removed $dir/$b"
    fi
  done
}

# Every link of ours, then the folders the install made once they are empty (rmdir takes
# empty folders only).
drop_aliases() {
  local dir=$MNT/$ALIASDIR b d
  for b in $ALL; do
    [[ -e $dir/$b || -L $dir/$b ]] || continue
    safe_rm_alias "$dir/$b" || return 1
    echo "removed $dir/$b"
  done
  d=$dir
  while [[ $d == $MNT/System/Volumes/?* && -d $d && ! -L $d ]]; do
    rmdir "$d" 2>/dev/null || break
    d=${d:h}
  done
  return 0
}

# The plug-ins of this run onto the mounted system volume with their links, and the legacy
# ones it leaves out off it.
put_decoders() {
  local b
  for b in $WANT; do
    [[ ! -d $MNT/$PLUGDIR/$b ]] || kext_file_version "$MNT/$PLUGDIR/$b" > /dev/null ||
      echo "the version of the $b there cannot be read; it is replaced"
    install_one "$BUNDLES/$b" "$b" || return 1
  done
  drop_stale_legacy || return 1
  drop_stale_jpeg || return 1
  link_aliases
}

# Creates the boot snapshot that makes the changes take effect at the next boot, then checks
# that it is the snapshot the Mac boots next, that no revert will delete it and that it is a
# system that boots. When bless fails or the result is not right, the Mac is set back to the
# snapshot it was going to boot before, and this fails, so the app does not report success.
# When diskutil does not say which snapshot boots next (no RootTo), the new snapshot is the one
# bless added, that it is the root is taken from bless, and the rest is checked; a missing key
# alone never sets the root back or fails the run.
bless_snapshot() { # what (for the messages)  want: present | absent | any
  local what=$1 want=$2 vol prev new rv known=0 u
  vol=$(system_volume) || return 1
  root_known "$vol" && known=1
  prev=$(root_snapshot "$vol")
  [[ -n $prev ]] || prev=$(booted_snapshot)
  local -a before=( ${(f)"$(snapshot_list "$vol" | awk -F'\t' '{ print $1 }')"} )
  note "snapshots before: $(snapshot_summary "$vol")"
  note "blessing a new boot snapshot..."
  if ! bless --folder "$MNT/System/Library/CoreServices" --bootefi --create-snapshot; then
    echo "bless failed: no boot snapshot was made, so the next boot will not use $what." >&2
    echo "The files on the system volume are already changed; run the same command again." >&2
    if (( known )); then
      rollback_root "$vol" "$prev"
    else
      note "diskutil does not say which snapshot this Mac boots next (no RootTo), so it was not checked that bless left it as it was"
    fi
    return 1
  fi
  if (( known )); then
    new=$(root_snapshot "$vol")
    if [[ -z $new || $new == "$prev" ]]; then
      echo "bless reported success, but this Mac is not set to boot a new snapshot (root: ${new:-none}), so $what does not take effect." >&2
      rollback_root "$vol" "$prev"
      return 1
    fi
  else
    new=""
    for u in ${(f)"$(snapshot_list "$vol" | awk -F'\t' '{ print $1 }')"}; do
      (( ${before[(Ie)$u]} )) || new=$u
    done
    if [[ -z $new ]]; then
      echo "bless reported success, but no new snapshot appeared on the system volume, so $what does not take effect. The files on the system volume are already changed; run the same command again." >&2
      return 1
    fi
    note "diskutil does not say which snapshot this Mac boots next (no RootTo): bless made $(snapshot_name "$vol" "$new"), and that the Mac boots it next is taken from bless"
  fi
  rv=$(revert_snapshot "$vol")
  if [[ -n $rv && $rv != "$new" ]]; then
    echo "the system volume is set to go back to $(snapshot_name "$vol" "$rv") at its next mount, which deletes the new snapshot, so $what does not take effect." >&2
    print -r -u2 -- "$UPDATE_ADVICE"
    rollback_root "$vol" "$prev"
    return 1
  fi
  note "snapshots after: $(snapshot_summary "$vol")"
  if ! verify_snapshot "$vol" "$new" "$want"; then
    echo "the new snapshot is not a system this Mac can boot as intended, so $what was not applied." >&2
    rollback_root "$vol" "$prev"
    return 1
  fi
  sync
  sleep 2
  if (( known )) && [[ $(root_snapshot "$vol") != "$new" ]]; then
    echo "the new snapshot is no longer the one this Mac boots next, so $what was not applied." >&2
    rollback_root "$vol" "$prev"
    return 1
  fi
  note "this Mac boots $(snapshot_name "$vol" "$new") next"
}

# The system volume must be the system this Mac boots next, and no macOS update may be staged
# on it: exits with 7 or 8 when that is not so. Run once the volume is mounted, before any
# change.
require_safe_volume() { # system-volume  what (for the message)
  require_volume_matches_root "$1" || { note "refused: the system volume is not safe to bless (exit 7)"; exit 7; }
  if update_staged "$1"; then
    echo "A macOS update is staged on the system volume: at the next boot Software Update sets the volume back to Apple's snapshot, and $2 would be gone. Nothing was changed." >&2
    print -r -u2 -- "$UPDATE_ADVICE"
    note "refused: a macOS update is staged (exit 8)"
    exit 8
  fi
}

do_repair() {
  need_root repair
  preflight
  [[ $HARD_OTHER -eq 0 ]] || { echo "preflight has blocking failures besides the plug-ins folder; aborting" >&2; emit_check >&2; exit 2; }
  local with_decoders=0
  [[ $SOFT_FAIL -eq 0 || $FORCE -eq 1 ]] && with_decoders=1
  if [[ $with_decoders -eq 1 ]]; then
    # before anything is changed
    local b
    for b in $WANT; do source_ok "$BUNDLES/$b" || exit 1; done
  fi
  local vol seal seal_uuid seal_name
  vol=$(system_volume) || exit 1
  note_start
  require_snapshot_boot
  seal=$(apple_snapshot "$vol")
  [[ -n "$seal" ]] || { echo "Apple's original system snapshot was not found on $vol" >&2; exit 5; }
  seal_uuid=${seal%%$'\t'*}
  seal_name=${seal#*$'\t'}
  mount_system || exit 1
  require_safe_volume "$vol" "the repair"
  SEALMNT=$(open_snapshot "$vol" "$seal_uuid" "$seal_name") || { echo "could not mount $seal_name" >&2; exit 5; }
  echo "pristine source: $seal_name"
  local sealbuild
  sealbuild=$(/usr/bin/plutil -extract ProductBuildVersion raw -o - "$SEALMNT/System/Library/CoreServices/SystemVersion.plist" 2>/dev/null)
  if [[ $sealbuild != "$(macos_build)" ]]; then
    echo "Apple's snapshot $seal_name is macOS ${sealbuild:-unknown}, not the $(macos_build) that runs; its plug-ins are not copied" >&2
    close_snapshot "$SEALMNT"
    exit 5
  fi
  restore_apple_plugins "$SEALMNT/$PLUGDIR" "$MNT/$PLUGDIR"
  local rc=$?
  close_snapshot "$SEALMNT"
  SEALMNT=""
  [[ $rc -eq 0 ]] || exit 6
  # install our decoders in the same snapshot (one reboot), unless the build is unvalidated
  local want=any
  local newer=""
  (( ALLOW_OLDER )) || newer=$(newer_decoders "$MNT/$PLUGDIR")
  if [[ -n $newer ]]; then
    with_decoders=0
    want=present
    note "kept the decoder plug-ins $newer, newer than this package's $(kext_file_version "$BUNDLES/$AV1") (Apple's plug-ins repaired only)"
  elif [[ $with_decoders -eq 1 ]]; then
    put_decoders || exit 1
    want=present
  else
    # an earlier install of ours may still be on the volume, and stays
    echo "driver build not validated: decoders NOT installed (Apple plug-ins repaired only)"
  fi
  bless_snapshot "the repair" $want || exit 1
  [[ $with_decoders -eq 1 ]] && dec_record_write install
  echo "OK: reboot to apply"
}

# Newer plug-ins stay: says so and ends the install well, with nothing changed.
keep_newer() { # plug-in folder
  local v
  (( ALLOW_OLDER )) && return 0
  v=$(newer_decoders "$1")
  [[ -n $v ]] || return 0
  echo "kept the decoder plug-ins $v, which are newer than this package's $(kext_file_version "$BUNDLES/$AV1"). Nothing was changed.$(pick " (--allow-older puts these in their place)" "")"
  exit 0
}

do_install() {
  need_root install
  # the ones that run now, unless this boot took them off; then, before the first change, the
  # ones of the next boot
  look_installed
  [[ $PENDING == remove ]] || keep_newer "$LIVE"
  preflight
  if [[ $HARD_FAIL -eq 1 ]]; then
    echo "preflight has blocking failures; aborting" >&2
    emit_check >&2
    exit 2
  fi
  if [[ $SOFT_FAIL -eq 1 && $FORCE -ne 1 ]]; then
    echo "driver build not validated; re-run with --force to override (GPU-hang risk)" >&2
    exit 3
  fi
  # before anything is changed
  local b
  for b in $WANT; do source_ok "$BUNDLES/$b" || exit 1; done
  local vol
  vol=$(system_volume) || exit 1
  note_start
  require_snapshot_boot
  mount_system || exit 1
  # sanity: the target must be the real system Plug-Ins folder, with Apple's plug-ins in it
  local -a mntbundles=( "$MNT/$PLUGDIR"/*.bundle(N) )
  [[ -d "$MNT/$PLUGDIR" && ! -e "$MNT/$PLUGDIR/Contents" && -d "$MNT/$PLUGDIR/AppleGVAHEVCDecoder.bundle" && ${#mntbundles} -ge 5 ]] \
    || { echo "system Plug-Ins folder looks damaged; not touching it ($(pick "'sudo install/decoders.sh repair'" "Decoder plug-ins > Repair in this window") restores Apple's plug-ins)" >&2; exit 4; }
  require_safe_volume "$vol" "the install"
  keep_newer "$MNT/$PLUGDIR"
  put_decoders || exit 1
  bless_snapshot "the install" present || exit 1
  dec_record_write install
  echo "OK: reboot to load the decoders"
}

# Takes the decoders off without changing the system volume: the Mac boots Apple's own sealed
# snapshot of this macOS again. The macOS installer made that snapshot, before any decoder, so
# it holds none; it is used only when it is the macOS that runs and holds none of our plug-ins.
# bless is given the system volume mounted writable (mount_system), the way it worked in
# Recovery on Izzy's Mac; a read-only mount such as / is refused there.
# bless --last-sealed-snapshot --bootefi copies the sealed snapshot's boot files. Should the Mac
# have to be set back to the snapshot it was going to boot (rollback_root, which copies none),
# those boot files stay, so the sealed snapshot is used only when its boot files (boot_files)
# equal that snapshot's: then setting it back is safe.
do_uninstall_sealed() {
  local vol seal uuid name d rc=0 v prev b known=0 sealboot prevboot
  vol=$(system_volume) || exit 1
  note_start
  require_snapshot_boot
  seal=$(apple_snapshot "$vol")
  [[ -n $seal ]] || { echo "Apple's original sealed snapshot was not found on $vol" >&2; exit 5; }
  uuid=${seal%%$'\t'*}
  name=${seal#*$'\t'}
  root_known "$vol" && known=1
  prev=$(root_snapshot "$vol")
  [[ -n $prev ]] || prev=$(booted_snapshot)
  if [[ $prev == "$uuid" ]]; then
    note "this Mac already boots Apple's sealed snapshot $name next; nothing to do"
    echo "OK: nothing to do"
    exit 0
  fi
  d=$(open_snapshot "$vol" "$uuid" "$name") || { echo "could not mount $name to check it" >&2; exit 5; }
  v=$(/usr/bin/plutil -extract ProductBuildVersion raw -o - "$d/System/Library/CoreServices/SystemVersion.plist" 2>/dev/null)
  [[ $v == "$(macos_build)" ]] ||
    { echo "Apple's sealed snapshot $name is macOS ${v:-unknown}, not the $(macos_build) that runs; not using it" >&2; rc=1; }
  [[ -f $d/System/Library/CoreServices/boot.efi ]] || { echo "Apple's sealed snapshot $name has no boot.efi; not using it" >&2; rc=1; }
  for b in $ALL; do
    [[ -e $d/$PLUGDIR/$b ]] && { echo "Apple's sealed snapshot $name holds $b, so it is not Apple's own system; not using it" >&2; rc=1; }
  done
  sealboot=$(boot_files "$d")
  close_snapshot "$d"
  if (( rc == 0 )); then
    d=$(open_snapshot "$vol" "$prev" "$(snapshot_name "$vol" "$prev")") || { echo "could not mount the snapshot this Mac boots next to compare its boot files" >&2; exit 5; }
    prevboot=$(boot_files "$d")
    close_snapshot "$d"
    if [[ -z $sealboot || $sealboot != "$prevboot" ]]; then
      echo "Apple's sealed snapshot $name does not have the same boot files (boot.efi, kernel collections) as $(snapshot_name "$vol" "$prev"), the snapshot this Mac boots next. If bless went wrong, this Mac could not be set back safely, so it is not used." >&2
      rc=1
    fi
  fi
  (( rc == 0 )) || { note "refused: Apple's sealed snapshot $name cannot be used safely (exit 5)"; exit 5; }
  mount_system || exit 1
  note "snapshots before: $(snapshot_summary "$vol")"
  note "setting this Mac back to Apple's sealed snapshot $name (it was going to boot $(snapshot_name "$vol" "$prev"))"
  if ! bless --mount "$MNT" --bootefi --last-sealed-snapshot; then
    echo "bless failed: this Mac stays set to boot the snapshot it was going to boot" >&2
    if (( known )); then
      rollback_root "$vol" "$prev"
    else
      note "diskutil does not say which snapshot this Mac boots next (no RootTo), so it was not checked that bless left it as it was"
    fi
    exit 1
  fi
  if (( known )); then
    if [[ $(root_snapshot "$vol") != "$uuid" ]]; then
      echo "bless reported success, but this Mac is not set to boot Apple's sealed snapshot $name" >&2
      rollback_root "$vol" "$prev"
      exit 1
    fi
  else
    note "diskutil does not say which snapshot this Mac boots next (no RootTo): that it boots $name next is taken from bless"
  fi
  dec_record_write remove
  note "snapshots after: $(snapshot_summary "$vol")"
  note "this Mac boots Apple's sealed snapshot $name next"
  echo "OK: reboot to apply"
}

do_uninstall() {
  need_root uninstall
  if [[ $SEALED -eq 1 ]]; then do_uninstall_sealed; exit $?; fi
  authroot_disabled || { echo "authenticated-root must be disabled" >&2; exit 1; }
  local vol
  vol=$(system_volume) || exit 1
  note_start
  require_snapshot_boot
  mount_system || exit 1
  require_volume_matches_root "$vol" || { note "refused: the system volume is not safe to bless (exit 7)"; exit 7; }
  if update_staged "$vol"; then
    note "warning: a macOS update is staged; Software Update may set the system volume back at the next boot (the decoders are gone then too)"
  fi
  local b any=0
  for b in $ALL; do [[ -e "$MNT/$PLUGDIR/$b" || -L "$MNT/$ALIASDIR/$b" ]] && any=1; done
  # The snapshot the Mac boots next can hold them while the volume does not (a run that failed
  # after removing them): a new snapshot is made then too.
  (( ${#ROOT_OURS} )) && any=1
  if (( ! any )); then
    note "no decoder plug-in is installed, on the system volume or in the snapshot this Mac boots next; nothing to remove"
    exit 0
  fi
  for b in $ALL; do safe_rm_bundle "$MNT/$PLUGDIR/$b" || exit 1; done
  drop_aliases || exit 1
  note "removed the decoder bundles and their links"
  bless_snapshot "the uninstall" absent || exit 1
  dec_record_write remove
  echo "OK: reboot to apply"
}

# Every way out of the script unmounts the system volume if this run mounted it. At top level
# on purpose: in zsh an EXIT trap set inside a function runs when that function returns.
trap unmount_system EXIT

case "$CMD" in
  check)
    preflight
    # check.sh's one look: the JSON answer too, from the same checks
    JSON_TO=$(check_json_to)
    [[ $JSON -eq 0 && -n $JSON_TO ]] && emit_check_json $CAN_INSTALL $BLOCK_OVERRIDABLE > "$JSON_TO"
    emit_check
    # the JSON form always ends with 0, as the front end expects; the text form tells a
    # script whether install would go ahead, or (an install of this boot that a repair
    # made, see emit_check_text) whether it is done
    look_installed
    if [[ $JSON -eq 1 || $CAN_INSTALL -eq 1 ]]; then exit 0
    elif [[ $PENDING == install && $REPAIRABLE -eq 1 ]]; then exit 0
    elif [[ $PENDING == none && $INSTALLED == newer && $SYS_DAMAGED -eq 0 ]]; then exit 0
    elif [[ $BLOCK_OVERRIDABLE -eq 1 ]]; then exit 3
    else exit 2
    fi ;;
  install)   do_install ;;
  repair)    do_repair ;;
  uninstall) do_uninstall ;;
  -h|--help|help) show_help ;;
  "") usage_error "no command given" ;;
  *) usage_error "unknown command '$CMD'" ;;
esac
