# common.zsh - what the installers in this folder share. It is read by them with "source";
# running it does nothing.
#
#   quarantine  cleared from the package when it is read (see below)
#   checks      add_check collects the result of each check, as text and as JSON
#   loading     what lets the decoder plug-ins into Safari's media processes
#   EFI         finding, mounting and unmounting the OpenCore EFI partition
#   staging     a package or a part's build folder, copied and checked before root uses it

# ---- quarantine ------------------------------------------------------------------------------
# sudo keeps the caller's PATH on macOS: only the system's own tools, whatever is in it
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

# A package unpacked from a downloaded zip carries macOS's quarantine flag, which can stop
# its unsigned helpers (lvprobe, kextentry, gpusensors) from running. The flag is cleared
# from the files of the package (the folder above this one), and from nothing else. Files
# the user cannot change keep it; the helpers then report their own error.
() {
  local top=${${(%):-%x}:A:h:h}
  [[ -d $top/install && -d $top/decode ]] || return 0
  # -s: a link in the folder loses the attribute itself; root never touches its target
  /usr/bin/xattr -drs com.apple.quarantine "$top" 2>/dev/null
  return 0
}

# ---- where the messages send you -------------------------------------------------------------
# The RyzenStatus GPU app carries these files in RyzenStatus GPU.app/Contents/Resources/GPU.
# Run from there, a message names the app's buttons instead of commands, build steps and
# folders of a checkout, which the person in front of the app does not have.
IN_APP=0
[[ ${${(%):-%x}:A:h:h} == *.app/Contents/Resources/GPU ]] && IN_APP=1
# The app runs a root-owned copy of these files from /private/tmp, and says where it came from.
[[ ${GPU_APP_ROOT:-} == *.app/Contents/Resources/GPU ]] && IN_APP=1
# pick <text for a checkout> <text for the app>
pick() { if (( IN_APP )); then print -rn -- "$2"; else print -rn -- "$1"; fi; }
# What a missing or broken file of the package means in the app.
APP_DAMAGED="this copy of RyzenStatus GPU is incomplete; open it again from a new download of the RyzenStatus DMG"

# ---- checks ----------------------------------------------------------------------------------
# A string as the inside of a JSON string: backslash, quote and the control characters
# that may appear in names and paths escaped; any other control character dropped.
jesc() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  s=${s//[[:cntrl:]]/}
  print -rn -- "$s"
}

CHECKS=()       # one JSON object per check
CHECK_LINES=()  # the same checks as text
add_check() { # id label status detail   (status: ok|warn|fail)
  CHECKS+=("{\"id\":\"$(jesc "$1")\",\"label\":\"$(jesc "$2")\",\"status\":\"$(jesc "$3")\",\"detail\":\"$(jesc "$4")\"}")
  local mark="ok  "
  [[ $3 == warn ]] && mark="warn"
  [[ $3 == fail ]] && mark="FAIL"
  CHECK_LINES+=("  $mark  $2: $4")
}

# One look per refresh: check.sh runs every part's text check once, and with
# GPU_CHECK_JSON_TO set a part's text check also writes its 'check --json' answer to that
# file, from the same look (the RyzenStatus GPU app reads both). Not as root: a root run
# writes nothing it was not asked for on its command line.
check_json_to() {
  [[ -n ${GPU_CHECK_JSON_TO:-} && $EUID -ne 0 ]] && print -r -- "$GPU_CHECK_JSON_TO"
}
# system_profiler's display report, which the decoders', the encoding fix's and the GPU
# sensors' checks read. check.sh runs them one after the other and lets them share one
# answer through GPU_CHECK_CACHE, a folder of its own; a part run alone asks macOS itself.
displays_report() {
  local c=${GPU_CHECK_CACHE:-}
  if [[ -n $c && -d $c && ! -L $c && -O $c && $EUID -ne 0 ]]; then
    if [[ ! -f $c/displays ]]; then
      /usr/sbin/system_profiler SPDisplaysDataType > "$c/displays.$$" 2>/dev/null
      /bin/mv -f "$c/displays.$$" "$c/displays"
    fi
    cat "$c/displays"
    return 0
  fi
  /usr/sbin/system_profiler SPDisplaysDataType 2>/dev/null
}

# ---- root-owned folders and packages --------------------------------------------------------
# A root script may only run from, or write to, a folder no other user can change. This is the
# rule for /usr/local/bin and /usr/local/libexec: every part of the path must be a real folder
# owned by root, writable by root only, with no ACL.
gpu_dir_unsafe() { # folder
  local d=$1 owner mode
  while [[ $d != / ]]; do
    if [[ -e $d || -L $d ]]; then
      [[ -d $d && ! -L $d ]] || { print -r -- "$d is not a folder"; return 0; }
      owner=$(/usr/bin/stat -f '%Su' "$d")
      mode=$(/usr/bin/stat -f '%Lp' "$d")
      [[ $owner == root ]] || { print -r -- "$d belongs to $owner, not root"; return 0; }
      (( (8#$mode & 8#022) == 0 )) || { print -r -- "$d can be written by others than root (mode $mode)"; return 0; }
      # an entry that also has extended attributes shows @ in the mode column, so look for
      # the ACL lines ls -lde prints after the first one
      [[ -n $(/bin/ls -lde "$d" 2>/dev/null | sed -n '2,$p') ]] &&
        { print -r -- "$d has an access control list"; return 0; }
    fi
    d=${d:h}
  done
  return 1
}

# Copies a package into a new root-only folder, makes the copy root-owned and checks every
# file against its SHA256SUMS. Sets STAGE_PKG to the copy; stage_cleanup removes every copy
# made in the run. With "listed", the folder is the build folder of a part, which holds what
# no installer takes from it as well (object files, test programs): only the files its
# SHA256SUMS names stay in the copy, and the reason of a refusal goes into STAGE_WHY for the
# script that asked to show, instead of to stderr.
STAGE_PKG=""
STAGE_DIRS=()
STAGE_WHY=""
# stage_package's way of refusing: the reason in STAGE_WHY, and on stderr as well unless the
# caller shows it itself. It returns 1, and so does the line that calls it.
stage_refuse() { # listed|package reason
  STAGE_WHY=$2
  [[ $1 == listed ]] || print -r -u2 -- "$2"
  return 1
}
stage_package() { # package folder [listed]
  local src=$1 keep=${2:-package} dst listed present
  STAGE_PKG=""
  STAGE_WHY=""
  [[ $EUID -eq 0 ]] || { stage_refuse $keep "only root can stage a package"; return 1; }
  [[ -f $src/SHA256SUMS && ! -L $src/SHA256SUMS ]] || { stage_refuse $keep "$src has no SHA256SUMS"; return 1; }
  dst=$(/usr/bin/mktemp -d /private/tmp/ryzenstatus-pkg.XXXXXX 2>/dev/null) ||
    { stage_refuse $keep "could not make a folder in /private/tmp for a copy of $src"; return 1; }
  if ! /bin/chmod 700 "$dst"; then
    /bin/rm -rf "$dst"
    stage_refuse $keep "could not make the folder of the copy of $src root-only"
    return 1
  fi
  if ! /usr/bin/ditto --norsrc --noextattr "$src" "$dst/pkg"; then
    /bin/rm -rf "$dst"
    stage_refuse $keep "could not copy $src"
    return 1
  fi
  if ! /usr/sbin/chown -R root:wheel "$dst/pkg" || ! /bin/chmod -R go-w "$dst/pkg" ||
     ! /bin/chmod -R -N "$dst/pkg" 2>/dev/null; then
    /bin/rm -rf "$dst"
    stage_refuse $keep "could not make the copy of $src root-owned"
    return 1
  fi
  if [[ $keep == listed ]] && ! stage_keep_listed "$dst/pkg"; then
    /bin/rm -rf "$dst"
    stage_refuse $keep "the copy of $src could not be reduced to the files of its SHA256SUMS"
    return 1
  fi
  if ! (cd "$dst/pkg" && /usr/bin/shasum -a 256 -c -s SHA256SUMS) ||
     [[ -n $(/usr/bin/find "$dst/pkg" -type l -print -quit) ]]; then
    /bin/rm -rf "$dst"
    stage_refuse $keep "the copy of $src does not match its SHA256SUMS"
    return 1
  fi
  listed=$(cd "$dst/pkg" && /usr/bin/awk '{ sub(/^[0-9a-f]+  /, ""); print }' SHA256SUMS | LC_ALL=C /usr/bin/sort)
  present=$(cd "$dst/pkg" && /usr/bin/find . -type f ! -path ./SHA256SUMS -print | LC_ALL=C /usr/bin/sort)
  if [[ $listed != "$present" ]]; then
    /bin/rm -rf "$dst"
    stage_refuse $keep "SHA256SUMS does not list exactly the files of $src"
    return 1
  fi
  STAGE_DIRS+=($dst)
  STAGE_PKG=$dst/pkg
}
# Leaves in a copy only the regular files its SHA256SUMS names, and the folders they are in:
# what the list does not name goes, and so does every link and anything that is not a file.
stage_keep_listed() { # copy
  local f
  local -A named
  while IFS= read -r f; do named[$f]=1; done < <(cd "$1" && /usr/bin/awk '{ sub(/^[0-9a-f]+  /, ""); print }' SHA256SUMS)
  while IFS= read -r -d '' f; do
    [[ -n ${named[$f]:-} && -f "$1/$f" && ! -L "$1/$f" ]] && continue
    /bin/rm -f -- "$1/$f" || return 1
  done < <(cd "$1" && /usr/bin/find . ! -type d ! -path ./SHA256SUMS -print0)
  (cd "$1" && /usr/bin/find . -depth -type d -empty ! -name . -exec /bin/rmdir {} \;)
}
stage_cleanup() {
  local d
  for d in $STAGE_DIRS; do /bin/rm -rf -- "$d"; done
  STAGE_DIRS=()
  STAGE_OF=()
  STAGE_PKG=""
  STAGE_DIR=""
}

# The folder a script takes the built files of a part from (decode/build, jpeg/build,
# resolve/build). The folder itself belongs to the user. So as root, outside the app, a
# script takes them from a checked copy: stage_package copies the folder into one of root's
# and checks it against the SHA256SUMS the part's build wrote (tools/sums.sh). One copy per
# folder and run. Inside the app the folder is in the copy the app made and checked before
# the script ran, and as the user nothing runs as root from anywhere: both take the folder
# itself.
# Sets STAGE_DIR to the folder to use. Returns 1, with STAGE_WHY set, when root has no
# checked copy: then nothing of the part may run or be installed. A folder inside a copy
# made in this run is a checked one already, and is not copied again.
typeset -gA STAGE_OF
STAGE_OF=()
STAGE_DIR=""
stage_build() { # folder
  local src=${1:A} d
  STAGE_WHY=""
  STAGE_DIR=$src
  (( IN_APP || EUID != 0 )) && return 0
  if [[ -z ${STAGE_OF[$src]:-} ]]; then
    for d in $STAGE_OF; do
      [[ $src == $d || $src == $d/* ]] && return 0
    done
    stage_package "$src" listed || return 1
    STAGE_OF[$src]=$STAGE_PKG
  fi
  STAGE_DIR=${STAGE_OF[$src]}
}
# A built file (a kext, a helper) as root uses it: the one in the copy stage_build made of its
# folder, or the file itself where no copy is needed. Sets STAGE_DIR to the file. Returns 1,
# with STAGE_WHY set, when root has no checked copy of it: then it may neither run nor be
# installed.
stage_file() { # file
  local f=${1:A}
  stage_build "${f:h}" || return 1
  if [[ $STAGE_DIR != ${f:h} && ! -e $STAGE_DIR/${f:t} ]]; then
    STAGE_WHY="$f is not named in the SHA256SUMS of ${f:h}"
    return 1
  fi
  STAGE_DIR=$STAGE_DIR/${f:t}
}
# What a script says when root has no checked copy of a part, and then it ends. The script's
# traps remove the copies made until then.
stage_stop() { # script name
  print -r -u2 -- "$1: as root it runs and installs only what it could copy into a folder of root's and check first, and it could not make that copy:"
  print -r -u2 -- "  ${STAGE_WHY:-the folder of the part could not be copied}"
  print -r -u2 -- "Nothing was changed. Build again with ./build.sh, or take a new package: both bring the SHA256SUMS of the folder, and a folder from before has none."
  exit 1
}

# ---- the GPU sensors' commands -------------------------------------------------------------
# sensors.sh copies gpucontrol and gpusensors to GPU_TOOL_DIR, a folder only root can change,
# and links them from /usr/local/bin for Terminal when that folder is root's too. Homebrew on
# an Intel Mac owns /usr/local and every folder under it, so a tool there could be replaced
# by the user before a program ran it as root. /Library/PrivilegedHelperTools is root's and
# lies outside that tree; its whole path is root's, with no group or other write.
# A command is known by the SHA-256 written down when it was installed (gpu_tool_record keeps
# it in the records folder, see "install records" below): only the file that was installed has
# it. A link in /usr/local/bin counts by what it resolves to and by nothing else: the binary it
# points at, in GPU_TOOL_DIR, under that same written-down hash. An identifier alone says
# less (a program signed ad hoc declares whatever identifier its maker chooses); it is what
# counts until a line is written.
GPU_TOOL_DIR=/Library/PrivilegedHelperTools
GPU_LINK_DIR=/usr/local/bin
GPU_TOOL_NAMES=(gpucontrol gpusensors)
gpu_tool_id() { /usr/bin/codesign -dv "$1" 2>&1 | sed -n 's/^Identifier=//p' | head -1; }
# True when the path is our command of that name: a plain file by its written-down SHA-256
# (or its identifier while nothing was written), a link only through its destination — the
# binary in GPU_TOOL_DIR, the one the hash was taken of. Anything else is someone else's.
gpu_tool_ours() { # path name
  local f=$1 t linked=0
  if [[ -L $f ]]; then
    t=$(/usr/bin/readlink "$f")
    [[ $t == $GPU_TOOL_DIR/$2 && -f $t ]] || return 1
    f=$t linked=1
  elif [[ ! -f $f ]]; then
    return 1
  fi
  local recorded=$(record_hash "tool-$2")
  if [[ -n $recorded ]]; then
    [[ $(files_hash "$f") == $recorded ]]
  elif (( linked )); then
    # a link is ours only through a recorded hash: its destination cannot say it by itself,
    # since a program declares whatever identifier its maker chose
    return 1
  else
    [[ $(gpu_tool_id "$f") == com.droga.$2 ]]
  fi
}
# Writes down the SHA-256 of a command of ours as it is now installed, so that from then on
# it is known by that hash. Prints why when it cannot (the install itself is done then).
gpu_tool_record() { # name file
  record_put "tool-$1" "hash=$(files_hash "$2")"
}

GPU_TOOLS_OURS=()
GPU_TOOLS_OTHER=()
gpu_tools_look() {
  local n f
  GPU_TOOLS_OURS=()
  GPU_TOOLS_OTHER=()
  for n in $GPU_TOOL_NAMES; do
    for f in $GPU_TOOL_DIR/$n $GPU_LINK_DIR/$n; do
      [[ -e $f || -L $f ]] || continue
      if gpu_tool_ours "$f" "$n"; then GPU_TOOLS_OURS+=($f)
      else GPU_TOOLS_OTHER+=($f); fi
    done
  done
}

# Prints the comment block at the top of a script, which is its help text.
help_of() { # script
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$1"
}

# ---- what lets the plug-ins into Safari's media processes ------------------------------------
# Those processes only map code macOS trusts (library validation). The plug-ins get in when
# one of these holds: AMFI is switched off, AMFIPass runs, the plug-ins are signed under a CA
# the Mac has been made to trust, or VCNVTLoader runs and lists them. See decode/loader/README.md.
# The boot arguments of this boot, and the kexts loaded now. A test stands in for either by
# setting VCNVT_BOOT_ARGS or VCNVT_LOADED_KEXTS (tests/amfidetect.sh); nothing else sets them,
# and with neither the system is asked as before.
boot_args() { print -r -- "${VCNVT_BOOT_ARGS-$(/usr/sbin/sysctl -n kern.bootargs 2>/dev/null)}"; }
loaded_kexts() { print -r -- "${VCNVT_LOADED_KEXTS-$(/usr/sbin/kextstat 2>/dev/null)}"; }
# The value of one boot argument as a number, or nothing when the argument is not there. Both
# forms a boot loader writes are taken, -name and name, with or without =value, and a switch
# with no value counts as 1 (the app counts it so: Sources/RyzenStatus/Core/Permissions.swift,
# promptsBlocked). 0x80 is read as hex, 128 as decimal; anything else is not a number.
boot_arg_number() { # name
  emulate -L zsh
  local name=$1 args=$(boot_args) a v hex found=0
  args=${args//$'\n'/ }
  for a in ${(s: :)args}; do
    case $a in
      ($name|-${name}) v=1; found=1 ;;
      (${name}=*|-${name}=*) v=${a#*=}; found=1 ;;
    esac
    (( found )) && break
  done
  (( found )) || return 0
  [[ -n $v ]] || v=1
  if [[ $v == 0[xX]* ]]; then
    hex=${v#0[xX]}
    [[ $hex =~ '^[0-9a-fA-F]+$' ]] || return 0
    print -r -- "$(( 16#$hex ))"
  else
    [[ $v =~ '^[0-9]+$' ]] || return 0
    print -r -- "$(( 10#$v ))"
  fi
}
# AMFI is out of the way at boot: amfi_get_out_of_my_way set to anything but 0, or amfi with bit
# 0x80 set. The app reads the same two arguments (Permissions.swift, promptsBlocked); before
# 1.90.1 the installer knew only the first, so a Mac booted with amfi=0x80 was told its loader
# kext was needed although nothing gets in the plug-ins' way there.
amfi_off() {
  local n=$(boot_arg_number amfi_get_out_of_my_way)
  [[ -n $n && $n != 0 ]] && return 0
  n=$(boot_arg_number amfi)
  [[ -n $n ]] && (( n & 0x80 )) && return 0
  return 1
}
# A loaded AMFIPass does nothing when Lilu or AMFIPass itself is switched off by boot-args:
# -amfipassoff and -liluoff, and the same names without the dash, with or without a value (0
# means it stays on). Lilu reads them with the kernel's own argument parser, which takes both
# spellings (Apple's PE_parse_boot_argn; Lilu's README lists the dashed ones).
amfipass_on() {
  loaded_kexts | grep -q 'com.dhinakg.AMFIPass' || return 1
  local n
  n=$(boot_arg_number amfipassoff); [[ -n $n && $n != 0 ]] && return 1
  n=$(boot_arg_number liluoff); [[ -n $n && $n != 0 ]] && return 1
  return 0
}
# The version of a loaded kext, or nothing when it is not loaded.
kext_version() { # bundle-id
  /usr/sbin/kextstat -l -b "$1" 2>/dev/null | awk '{print $7}' | tr -d '()'
}
# A property of the running VCNVTLoader (Status, AllowedBuilds, ...); nothing when it is not running.
loader_prop() { # name
  /usr/sbin/ioreg -r -c VCNVTLoader -l 2>/dev/null | sed -n "s/.*\"$1\" = \"*\([^\"]*\)\"*\$/\1/p" | head -1
}
# The MPEG-2, VC-1 and MPEG-4 plug-ins. They are built, and the loader kext lists them, but
# the installers leave them alone unless VCNVT_LEGACY_DECODERS=1 (decoders.sh --legacy,
# install.sh --with-legacy-decoders): they have not run through VideoToolbox on a GPU yet.
# Removing takes them off either way.
LEGACY_BUNDLES=(MPEG2VCNDecoder.bundle VC1VCNDecoder.bundle MPEG4VCNDecoder.bundle)
legacy_on() { [[ ${VCNVT_LEGACY_DECODERS:-0} == 1 ]]; }
# The JPEG and Motion JPEG plug-in. It decodes through the VCNJpeg kext (install/jpeg.sh), not
# through Apple's video driver, and the installers leave it alone unless VCNVT_JPEG_DECODER=1
# (decoders.sh --jpeg, install.sh --with-jpeg). Removing takes it off either way.
JPEG_BUNDLE=JPEGVCNDecoder.bundle
jpeg_on() { [[ ${VCNVT_JPEG_DECODER:-0} == 1 ]]; }
# The executable of a plug-in bundle in a folder.
plugin_exe() { print -r -- "$1/$2/Contents/MacOS/${2%.bundle}"; } # folder bundle
# The code directory hash of a bundle or program: what identifies one exact build.
cdhash_of() { codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/{print $2}'; }
# True when the VCNVTLoader kext at a folder lists the code of a bundle.
kext_lists() { # kext-dir bundle
  local h=$(cdhash_of "$2") exe=$1/Contents/MacOS/VCNVTLoader
  [[ -n "$h" && -f $exe ]] || return 1
  /usr/bin/xxd -p "$exe" | tr -d '\n' | grep -q "$h"
}
# Does macOS accept these Mach-O files in a protected program right now? Asked with lvprobe
# (decode/build/lvprobe), which loads nothing. Returns 0 yes, 1 no, 2 could not ask, and
# sets PROBE_WHY to the kernel's reason when the answer is not yes.
# As root, outside the app, lvprobe runs from a checked copy of its folder (stage_build),
# never from the folder itself.
PROBE_WHY=""
lv_accepts() { # probe file...
  local probe=$1 out rc had=${#STAGE_OF}
  shift
  stage_build "${probe:h}" || { PROBE_WHY="lvprobe was not run: ${STAGE_WHY}"; return 2; }
  probe=$STAGE_DIR/${probe:t}
  out=$("$probe" "$@" 2>&1)
  rc=$?
  # A copy made only to ask this is removed with the question. One a script made for its whole
  # run, to install from as well (loader.sh), stays until the script removes it.
  (( had )) || stage_cleanup
  PROBE_WHY=$(print -r -- "$out" | sed -n 's/^refused [^:]*: //p; s/^error   [^:]*: //p' | head -1)
  return $rc
}

# ---- the OpenCore EFI partition --------------------------------------------------------------
# Every EFI partition of this Mac, one diskNsM per line. Nothing is mounted.
efi_ids() {
  local id
  for id in $(/usr/sbin/diskutil list 2>/dev/null | awk '$2 == "EFI" {print $NF}'); do
    [[ $id =~ '^disk[0-9]+s[0-9]+$' ]] && print -r -- $id
  done
}
# One field of "diskutil info", for example: efi_field disk0s1 'Mount Point'
efi_field() { # id field
  /usr/sbin/diskutil info "$1" 2>/dev/null | awk -F': *' -v f="$2" '$1 ~ "^ *" f "$" {print $2; exit}'
}
# The partition GUID inside an OpenCore boot-path: the text between "GPT," and the next comma.
boot_path_guid() { # boot-path
  print -r -- "$1" | sed -n 's/.*GPT,\([0-9A-Fa-f-]\{36\}\),.*/\1/p'
}
# The partition OpenCore started from, from its boot-path variable (only there when
# ExposeSensitiveData has bit 0x1). Prints diskNsM and returns 0; returns 1 when OpenCore does
# not tell; returns 2 when it names a partition that is not one of the EFI partitions listed
# here (OpenCore on a USB stick's data partition, for example): then no other EFI may be
# taken in its place.
efi_booted() {
  local guid=$(boot_path_guid "$(/usr/sbin/nvram 4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:boot-path 2>/dev/null)")
  [[ -n $guid ]] || return 1
  local id
  for id in $(efi_ids); do
    if [[ ${(U)$(efi_field $id 'Disk / Partition UUID')} == ${(U)guid} ]]; then
      print -r -- $id
      return 0
    fi
  done
  print -r -- $guid
  return 2
}

# ---- telling two OpenCore copies apart ---------------------------------------------------------
# When OpenCore does not say where it started from and more than one EFI partition holds it,
# the kexts this Mac is running now tell the copies apart: the copy it started from holds the
# same versions. An old copy on another disk (the usual case) holds older versions of some of
# them. For each copy: the kexts its config.plist injects into this kernel (Kernel > Add,
# enabled, for x86_64, inside MinKernel/MaxKernel) that are running, counted twice, by
# whether the running one has the same version or another one. A kext that is not running
# counts for neither (no matching hardware, codeless kexts), nor does one without a version.
# Prints "<same> <other>" for the EFI/OC folder given.
efi_running_match() { # folder-with-Kexts-and-config.plist
  local oc=$1 loaded i entry bundle exe plist minv maxv arch id ver same=0 other=0 running
  local kernel=${VCNVT_KERNEL_RELEASE-$(/usr/bin/uname -r)}
  autoload -Uz is-at-least
  loaded=$(loaded_kexts)
  for (( i = 0; i < 512; i++ )); do
    entry=$(/usr/bin/plutil -extract Kernel.Add.$i json -o - "$oc/config.plist" 2>/dev/null) || break
    [[ $entry == *'"Enabled":true'* ]] || continue
    bundle=$(print -r -- "$entry" | sed -n 's/.*"BundlePath":"\([^"]*\)".*/\1/p')
    exe=$(print -r -- "$entry" | sed -n 's/.*"ExecutablePath":"\([^"]*\)".*/\1/p')
    plist=$(print -r -- "$entry" | sed -n 's/.*"PlistPath":"\([^"]*\)".*/\1/p')
    minv=$(print -r -- "$entry" | sed -n 's/.*"MinKernel":"\([^"]*\)".*/\1/p')
    maxv=$(print -r -- "$entry" | sed -n 's/.*"MaxKernel":"\([^"]*\)".*/\1/p')
    arch=$(print -r -- "$entry" | sed -n 's/.*"Arch":"\([^"]*\)".*/\1/p')
    bundle=${bundle//\\\//\/}
    plist=${plist//\\\//\/}
    [[ -n $bundle && -n $exe ]] || continue
    [[ -z $arch || $arch == Any || $arch == x86_64 ]] || continue
    [[ -z $minv ]] || is-at-least $minv $kernel || continue
    # OpenCore reads MaxKernel 25.0.0 as "any 25": the same here, plus a plain comparison.
    [[ -z $maxv ]] || is-at-least $kernel $maxv ||
      [[ ${kernel%%.*} == ${maxv%%.*} && ${maxv#*.} == 0.0 ]] || continue
    id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$oc/Kexts/$bundle/${plist:-Contents/Info.plist}" 2>/dev/null)
    ver=$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$oc/Kexts/$bundle/${plist:-Contents/Info.plist}" 2>/dev/null)
    [[ -n $id && -n $ver ]] || continue
    running=$(print -r -- "$loaded" | awk -v id="$id" '{for (i = 1; i < NF; i++) if ($i == id) {v = $(i+1); gsub(/[()]/, "", v); print v; exit}}')
    [[ -n $running ]] || continue
    if [[ $running == $ver ]]; then (( same++ )); else (( other++ )); fi
  done
  print -r -- "$same $other"
}
# The whole disk (disk1) that macOS runs from, or nothing. A test stands in with VCNVT_ROOT_STORE.
root_whole_disk() {
  local store=${VCNVT_ROOT_STORE-$(/usr/sbin/diskutil info / 2>/dev/null | awk -F': *' '/APFS Physical Store/ {print $2; exit}')}
  [[ $store =~ '^disk[0-9]+s[0-9]+$' ]] && print -r -- ${store%s*}
}
# Picks one of EFI_CANDIDATES from EFI_TB_MATCH (id -> "<same> <other>" of efi_running_match)
# and EFI_TB_DISK (id -> its whole disk): of the copies with no running kext of another
# version, the one with the most running kexts of the same version. When that leaves more
# than one (identical copies), the one on the disk macOS runs from, said to be a guess. Sets
# EFI_TB_ID and EFI_TB_WHY and returns 0, or returns 1 when nothing tells them apart.
typeset -gA EFI_TB_MATCH EFI_TB_DISK
EFI_TB_ID=""
EFI_TB_WHY=""
efi_tiebreak() {
  local id same other best=-1 root
  local -a clean=() top=() ondisk=() differs=() rest=()
  EFI_TB_ID=""
  EFI_TB_WHY=""
  for id in $EFI_CANDIDATES; do
    other=${${EFI_TB_MATCH[$id]:-0 0}#* }
    if (( other )); then differs+=($id); else clean+=($id); fi
  done
  for id in $clean; do
    same=${${EFI_TB_MATCH[$id]:-0 0}% *}
    if (( same > best )); then best=$same; top=($id); elif (( same == best )); then top+=($id); fi
  done
  (( best > 0 )) || return 1
  if (( ${#top} == 1 )); then
    EFI_TB_ID=$top[1]
    EFI_TB_WHY="it holds the same versions of the $best kexts this Mac is running"
    (( ${#differs} )) && EFI_TB_WHY+="; ${(j:, :)differs} holds other versions of some of them"
    rest=(${clean:#$EFI_TB_ID})
    (( ${#rest} )) && EFI_TB_WHY+="; ${(j:, :)rest} holds fewer of them"
    return 0
  fi
  root=$(root_whole_disk)
  [[ -n $root ]] || return 1
  for id in $top; do [[ ${EFI_TB_DISK[$id]:-} == $root ]] && ondisk+=($id); done
  (( ${#ondisk} == 1 )) || return 1
  EFI_TB_ID=$ondisk[1]
  rest=(${top:#$EFI_TB_ID})
  EFI_TB_WHY="a guess: ${(j: and :)top} hold the same kexts this Mac is running, and $EFI_TB_ID is on the disk macOS runs from ($root). If this Mac starts OpenCore from ${(j: or :)rest}, run again with --efi $rest[1]"
  return 0
}

MOUNTED_BY_US=0
EFI_MP=""
OPEN_ID=""
# 1 once a signal ended the run (the traps the scripts set). A mount that was still going when
# the trap ran finishes after it, so the mount checks this and unmounts what it just mounted.
STOPPED=0
# The trap a script sets for a signal: says so, and unmounts the partition a run may have open.
efi_stop() {
  STOPPED=1
  [[ -n $OPEN_ID ]] && efi_close "$OPEN_ID"
  OPEN_ID=""
}

# Finds the EFI partition this Mac started OpenCore from, for a run that was not told which
# one. Sets EFI_FOUND and returns 0; returns 1 with EFI_FIND_WHY set (and EFI_CANDIDATES
# listing the partitions that hold OpenCore) when it cannot tell. First what OpenCore itself
# says (boot-path), else the only EFI partition that holds OpenCore, else the one whose kexts
# match what this Mac is running (efi_tiebreak). A partition that is not mounted is mounted
# read-only, to look inside it (so it needs root), and unmounted again right after; while one
# is open, OPEN_ID names it, so the caller's exit trap unmounts it if the run is stopped. Only
# the partition a run goes on with is mounted again, for writing (efi_open).
EFI_FOUND=""
EFI_FIND_WHY=""
EFI_FIND_KIND=""   # when it cannot tell: ambiguous | foreign | none (for efi_choice_help)
EFI_CANDIDATES=()
efi_find_opencore() {
  local id rc mp
  local -a unmountable=()
  EFI_FOUND=""
  EFI_FIND_WHY=""
  EFI_FIND_KIND=""
  EFI_CANDIDATES=()
  EFI_TB_MATCH=()
  EFI_TB_DISK=()
  id=$(efi_booted)
  rc=$?
  if (( rc == 0 )); then
    EFI_FOUND=$id
    EFI_FIND_WHY="OpenCore says this Mac started from it"
    return 0
  fi
  if (( rc == 2 )); then
    EFI_FIND_WHY="OpenCore says this Mac started from partition $id, which is not one of the EFI partitions diskutil lists, so no other one is taken in its place"
    EFI_FIND_KIND=foreign
    return 1
  fi
  for id in $(efi_ids); do
    if [[ $(efi_field $id Mounted) != Yes ]]; then
      # read-only: to look inside, nothing is written to a partition that may be someone else's.
      # It counts as open from before the mount on, so a trap that ends the run meanwhile
      # unmounts it.
      OPEN_ID=$id
      MOUNTED_BY_US=1
      /usr/sbin/diskutil mount readOnly $id >/dev/null 2>&1 || { OPEN_ID=""; MOUNTED_BY_US=0; unmountable+=($id); continue; }
      # A signal that ended the run while this mount was still going: it is mounted now, and the
      # trap that ran could not unmount it.
      if (( STOPPED )); then efi_close $id; OPEN_ID=""; exit 130; fi
    fi
    mp=$(efi_field $id 'Mount Point')
    if [[ -n $mp && -f $mp/EFI/OC/config.plist && -f $mp/EFI/OC/OpenCore.efi ]]; then
      EFI_CANDIDATES+=($id)
      EFI_TB_MATCH[$id]=$(efi_running_match $mp/EFI/OC)
      EFI_TB_DISK[$id]=$(efi_field $id 'Part of Whole')
    fi
    if [[ $OPEN_ID == $id ]]; then
      efi_close $id >/dev/null
      OPEN_ID=""
    fi
  done
  case ${#EFI_CANDIDATES} in
    1) EFI_FOUND=$EFI_CANDIDATES[1]
       EFI_FIND_WHY="the only EFI partition that holds OpenCore" ;;
    0) EFI_FIND_KIND=none
       if (( ${#unmountable} )); then
         EFI_FIND_WHY="${(j:, :)unmountable} could not be mounted to look inside (this needs sudo)"
       else
         EFI_FIND_WHY="no EFI partition with OpenCore was found; if yours is on a disk that is not connected, connect it"
       fi ;;
    *) if efi_tiebreak; then
         EFI_FOUND=$EFI_TB_ID
         EFI_FIND_WHY="of the EFI partitions that hold OpenCore (${(j:, :)EFI_CANDIDATES}), $EFI_TB_WHY"
       else
         EFI_FIND_KIND=ambiguous
         EFI_FIND_WHY="more than one EFI partition holds OpenCore (${(j:, :)EFI_CANDIDATES}), OpenCore does not say which one this Mac started from, and the kexts this Mac is running do not tell them apart"
       fi ;;
  esac
  # A partition macOS cannot mount (a damaged or foreign FAT, another system's EFI) is not
  # where a kext can be put anyway; say it was skipped, so a wrong pick can be corrected
  # with --efi. A kext on the wrong EFI is not loaded, and check.sh reports that.
  if [[ -n $EFI_FOUND ]] && (( ${#unmountable} )); then
    EFI_FIND_WHY+="; ${(j:, :)unmountable} could not be mounted and was not looked into"
  fi
  [[ -n $EFI_FOUND ]] && return 0
  return 1
}

# The same choice for a plan or a check, before any password: no root, and nothing is
# mounted, so a partition that is not mounted is not looked into. Sets EFI_GUESS to one of
#   found      EFI_GUESS_ID is the partition an install takes: the one OpenCore says it
#              started from, or, when every EFI partition is mounted, the only one that holds
#              OpenCore or the one whose kexts match what this Mac is running (efi_tiebreak)
#   open       the install decides, after the password: it mounts the partitions that are
#              not mounted now to look inside
#   ambiguous  more than one mounted EFI partition holds OpenCore, OpenCore does not say
#              which one this Mac started from, and the running kexts do not tell them apart
#   foreign    OpenCore says it started from a partition that is not an EFI partition
#   none       every EFI partition is mounted and none holds OpenCore
# With ambiguous, foreign and none an install that is not told the partition stops before
# its first change. EFI_GUESS_WHY says why, and EFI_CANDIDATES lists the mounted partitions
# that hold OpenCore.
EFI_GUESS=""
EFI_GUESS_ID=""
EFI_GUESS_WHY=""
efi_guess() {
  local id rc mp
  local -a unmounted=()
  EFI_GUESS=""
  EFI_GUESS_ID=""
  EFI_GUESS_WHY=""
  EFI_CANDIDATES=()
  EFI_TB_MATCH=()
  EFI_TB_DISK=()
  id=$(efi_booted)
  rc=$?
  if (( rc == 0 )); then
    EFI_GUESS=found
    EFI_GUESS_ID=$id
    EFI_GUESS_WHY="OpenCore says this Mac started from it"
    return 0
  fi
  if (( rc == 2 )); then
    EFI_GUESS=foreign
    EFI_GUESS_WHY="OpenCore says this Mac started from partition $id, which is not one of the EFI partitions diskutil lists, so no other one is taken in its place"
    return 0
  fi
  for id in $(efi_ids); do
    if [[ $(efi_field $id Mounted) != Yes ]]; then
      unmounted+=($id)
      continue
    fi
    mp=$(efi_field $id 'Mount Point')
    if [[ -n $mp && -f $mp/EFI/OC/config.plist && -f $mp/EFI/OC/OpenCore.efi ]]; then
      EFI_CANDIDATES+=($id)
      EFI_TB_MATCH[$id]=$(efi_running_match $mp/EFI/OC)
      EFI_TB_DISK[$id]=$(efi_field $id 'Part of Whole')
    fi
  done
  if (( ${#EFI_CANDIDATES} > 1 )) && (( ${#unmounted} == 0 )) && efi_tiebreak; then
    EFI_GUESS=found
    EFI_GUESS_ID=$EFI_TB_ID
    EFI_GUESS_WHY="of the EFI partitions that hold OpenCore (${(j:, :)EFI_CANDIDATES}), $EFI_TB_WHY"
  elif (( ${#EFI_CANDIDATES} > 1 )) && (( ${#unmounted} )) && efi_tiebreak; then
    EFI_GUESS=open
    EFI_GUESS_WHY="of the mounted EFI partitions that hold OpenCore (${(j:, :)EFI_CANDIDATES}), $EFI_TB_WHY; ${(j:, :)unmounted} is not mounted, so the install looks into it after the password and decides then"
  elif (( ${#EFI_CANDIDATES} > 1 )); then
    EFI_GUESS=ambiguous
    EFI_GUESS_WHY="more than one EFI partition holds OpenCore (${(j:, :)EFI_CANDIDATES}), OpenCore does not say which one this Mac started from, and the kexts this Mac is running do not tell them apart"
  elif (( ${#unmounted} )); then
    EFI_GUESS=open
    if (( ${#EFI_CANDIDATES} )); then
      EFI_GUESS_WHY="$EFI_CANDIDATES[1] holds OpenCore; ${(j:, :)unmounted} is not mounted, so it is looked into only when installing, after the password. If it holds OpenCore too, the install compares both with the kexts this Mac is running, and stops before changing anything when they do not tell them apart"
    else
      EFI_GUESS_WHY="no mounted EFI partition holds OpenCore; the install mounts ${(j:, :)unmounted} to look, after the password. If none or more than one holds OpenCore, it stops before changing anything and says what to do"
    fi
  elif (( ${#EFI_CANDIDATES} )); then
    EFI_GUESS=found
    EFI_GUESS_ID=$EFI_CANDIDATES[1]
    EFI_GUESS_WHY="the only EFI partition that holds OpenCore"
  else
    EFI_GUESS=none
    EFI_GUESS_WHY="no EFI partition with OpenCore was found; if yours is on a disk that is not connected, connect it"
  fi
  return 0
}
# What to do when the EFI partition cannot be chosen without being told, in plain words:
# for a plan, a check, or an install that stopped. kind is EFI_GUESS or EFI_FIND_KIND;
# the second argument is the script and its options, for the Terminal line ("install.sh
# --with-sensors", "loader.sh install").
efi_choice_help() { # kind "script [options]"
  local kind=$1 script=${2%% *} opts=""
  [[ $2 == *" "* ]] && opts=" ${2#* }"
  local term
  if (( IN_APP )); then
    local dir=${GPU_APP_ROOT:+$GPU_APP_ROOT/install}
    term="name the partition in Terminal: sudo '${dir:-$SELF_DIR}/$script'$opts --efi diskNsM (diskutil list shows them)"
  else
    term="name it: sudo install/$script$opts --efi diskNsM (diskutil list shows them)"
  fi
  case $kind in
    ambiguous) print -rn -- "What to do: if the other OpenCore is on a USB stick or a disk you can disconnect, disconnect it and try again. Or set bit 0x1 in OpenCore's Misc > Security > ExposeSensitiveData and reboot: this Mac then says which EFI partition it started from, and the choice is made for you. Or $term." ;;
    foreign)   print -rn -- "What to do: start this Mac from the EFI partition the kexts should go on and try again, or $term." ;;
    *)         print -rn -- "What to do: connect the disk that holds your OpenCore EFI and try again, or $term." ;;
  esac
}

# Mounts an EFI partition if needed and checks that it holds OpenCore. Sets EFI_MP to its
# mount point. With "lilu" as second argument it must also hold Lilu.kext.
efi_open() { # id [lilu]
  local id=$1 want_lilu=${2:-}
  [[ $id =~ '^disk[0-9]+s[0-9]+$' ]] || { echo "bad EFI partition '$id'" >&2; return 1; }
  local info=$(/usr/sbin/diskutil info "$id" 2>/dev/null)
  print -r -- "$info" | grep -qE 'Partition Type: +EFI$' || { echo "$id is not an EFI partition" >&2; return 1; }
  # A partition that is mounted read-only (efi_find_opencore mounts one so to look inside it;
  # when it could not be unmounted, or someone mounted it so, it is still that way) is
  # unmounted and mounted again, for writing.
  local mp=$(efi_field "$id" 'Mount Point')
  if [[ -n $mp ]] && mount | grep -F -- " on $mp (" | grep -q read-only; then
    /usr/sbin/diskutil unmount "$id" >/dev/null 2>&1 || { sleep 2; /usr/sbin/diskutil unmount "$id" >/dev/null 2>&1; }
    info=$(/usr/sbin/diskutil info "$id" 2>/dev/null)
  fi
  if ! print -r -- "$info" | grep -qE 'Mounted: +Yes'; then
    /usr/sbin/diskutil mount "$id" >/dev/null || { echo "could not mount $id" >&2; return 1; }
    MOUNTED_BY_US=1
    # as in efi_find_opencore: a signal that ended the run while this mount was still going
    if (( STOPPED )); then efi_close "$id"; exit 130; fi
  fi
  EFI_MP=$(efi_field "$id" 'Mount Point')
  [[ -n "$EFI_MP" && -f $EFI_MP/EFI/OC/config.plist && -f $EFI_MP/EFI/OC/OpenCore.efi ]] \
    || { echo "$id has no OpenCore (EFI/OC/config.plist and OpenCore.efi) — pick the EFI your Mac boots from" >&2; efi_close "$id"; return 1; }
  if [[ $want_lilu == lilu && ! -d $EFI_MP/EFI/OC/Kexts/Lilu.kext ]]; then
    echo "$id has no Lilu.kext in EFI/OC/Kexts; the kext needs Lilu" >&2
    efi_close "$id"
    return 1
  fi
  echo "EFI $id at $EFI_MP"
}
# Unmounts the partition again, but only when efi_open mounted it.
efi_close() { # id
  if (( MOUNTED_BY_US )); then
    # Spotlight can hold a partition that was just mounted for a moment: one more try.
    if /usr/sbin/diskutil unmount "$1" >/dev/null 2>&1 ||
       { sleep 2; /usr/sbin/diskutil unmount "$1" >/dev/null 2>&1; }; then
      echo "unmounted $1"
    else
      echo "note: $1 could not be unmounted; it stays mounted" >&2
    fi
    MOUNTED_BY_US=0
  fi
}

# ---- install records -------------------------------------------------------------------------
# A check runs without root, so it cannot look into an EFI partition that is not mounted, and
# an install unmounts the partition it mounted. So that the check after an install still
# knows what the next boot loads, an install that put a kext on an EFI partition writes a
# record of it, and its uninstall deletes it:
#   /Library/Application Support/RyzenStatus GPU/installed-<kext name>.txt
# owned by root, mode 644, one "key=value" per line: boot (kern.bootsessionuuid of the boot
# the install ran in), partition (the partition's UUID; disk numbers change between boots),
# name (the volume name), id (diskNsM then), bundle, version and hash (SHA-256 of what
# identifies the build). A check takes a record only from the same boot session, only for the
# build it carries, and only for a partition it cannot look into now: a mounted EFI shows what
# is really there, and that wins.
#
# The decoders keep a record of their own there, installed-decoders.txt, in its own format
# (decoders.sh says which); record_put, record_file and record_drop are what it shares.
#
# VCNVT_FAKE_RECORDS is for testing only (tests/loader_install.sh): a folder of the user's
# for the records instead, honoured only together with --efi-folder, or with RECORD_FAKE_OK
# set to 1 by the script itself (decoders.sh does that for check only, which changes
# nothing). The record of an install to a folder (partition "folder:<path>") is written
# only then.
RECORD_DIR="/Library/Application Support/RyzenStatus GPU"
# set here, so a value from the environment never counts
RECORD_FAKE_OK=0
record_test() { [[ -n ${VCNVT_FAKE_RECORDS:-} && ( -n ${EFI_DIR:-} || $RECORD_FAKE_OK == 1 ) ]]; }
record_dir() { if record_test; then print -r -- ${VCNVT_FAKE_RECORDS:A}; else print -r -- $RECORD_DIR; fi; }
# The owner the folder and the records must have: root, or the user in test mode.
record_owner() { if record_test; then /usr/bin/id -un; else print -r -- root; fi; }
boot_session() { /usr/sbin/sysctl -n kern.bootsessionuuid 2>/dev/null; }
# True when the path is a real folder (no link), owned by the expected owner and writable by
# it only.
record_safe_dir() { # path
  [[ -d $1 && ! -L $1 ]] || return 1
  [[ $(/usr/bin/stat -f '%Su' "$1") == $(record_owner) ]] || return 1
  (( (8#$(/usr/bin/stat -f '%Lp' "$1") & 8#022) == 0 ))
}
# Writes the record installed-<name>.txt, one line per argument after the name; prints why
# when it cannot (the install itself is done then). The new file takes the place of the old
# one in one move, so a reader never sees half of it.
record_put() { # record-name line...
  local dir=$(record_dir) owner=$(record_owner)
  local file=$dir/installed-$1.txt
  local tmp=$dir/.installed-$1.txt.$$
  shift
  if ! record_test; then
    (( EUID == 0 )) || { print -r -- "note: no install record written (not root)"; return 1; }
    record_safe_dir "${dir:h}" || { print -r -- "note: no install record written: ${dir:h} is not a folder of root's"; return 1; }
    if [[ ! -e $dir && ! -L $dir ]]; then
      /bin/mkdir -m 755 "$dir" || { print -r -- "note: no install record written: cannot make $dir"; return 1; }
    fi
  fi
  record_safe_dir "$dir" || { print -r -- "note: no install record written: $dir is not a folder of $owner's, writable by it only"; return 1; }
  if [[ -L $file || ( -e $file && ! -f $file ) ]]; then
    print -r -- "note: no install record written: $file is not a plain file"
    return 1
  fi
  /bin/rm -f -- "$tmp"
  ( umask 022
    print -rl -- "$@" > "$tmp" ) &&
    /bin/chmod 644 "$tmp" && /bin/mv -f -- "$tmp" "$file" ||
    { /bin/rm -f -- "$tmp"; print -r -- "note: the install record could not be written to $file"; return 1; }
}
# Writes the record of a kext install; prints why when it cannot (the install itself is done
# then).
record_write() { # kext-name partition name id bundle version hash
  record_put "$1" "boot=$(boot_session)" "partition=$2" "name=$3" "id=$4" "bundle=$5" "version=$6" "hash=$7"
}
# Deletes installed-<name>.txt, if it is a plain file in a safe folder, whoever asks.
record_drop() { # record-name
  local dir=$(record_dir)
  local file=$dir/installed-$1.txt
  record_safe_dir "$dir" || return 0
  [[ -f $file && ! -L $file ]] && /bin/rm -f -- "$file"
  return 0
}
# Deletes the record, if there is one (a plain file in a safe folder only).
record_remove() { # kext-name
  if ! record_test; then
    # an uninstall from a folder leaves the record of a partition alone
    [[ -z ${EFI_DIR:-} ]] && (( EUID == 0 )) || return 0
  fi
  record_drop "$1"
}
# Prints the path of installed-<name>.txt when it is safe to believe: a plain file of the
# expected owner, writable by it only, in a safe folder. Returns 1 otherwise.
record_file() { # record-name
  local dir=$(record_dir)
  local file=$dir/installed-$1.txt
  record_safe_dir "$dir" || return 1
  [[ -f $file && ! -L $file && $(/usr/bin/stat -f '%Su' "$file") == $(record_owner) ]] || return 1
  (( (8#$(/usr/bin/stat -f '%Lp' "$file") & 8#022) == 0 )) || return 1
  print -r -- "$file"
}
# Prints the hash a record wrote down (the value of its hash line), or nothing: only from a
# record that is safe to believe (record_file), whichever boot it is from. What a record of
# the tools in /usr/local/bin says is read this way.
record_hash() { # record-name
  local file line
  file=$(record_file "$1") || return 0
  while IFS= read -r line; do
    case $line in hash=*) print -r -- ${line#hash=} ;; esac
  done < "$file"
}
# Reads the record of this boot session. Sets REC_PARTITION, REC_NAME, REC_ID, REC_BUNDLE,
# REC_VERSION and REC_HASH and returns 0; returns 1 when there is none, it is not safe to
# believe (a link, another owner, writable by others) or it is from another boot.
REC_PARTITION="" REC_NAME="" REC_ID="" REC_BUNDLE="" REC_VERSION="" REC_HASH=""
record_read() { # kext-name
  REC_PARTITION="" REC_NAME="" REC_ID="" REC_BUNDLE="" REC_VERSION="" REC_HASH=""
  local file
  file=$(record_file "$1") || return 1
  local line boot=""
  while IFS= read -r line; do
    case $line in
      boot=*)      boot=${line#*=} ;;
      partition=*) REC_PARTITION=${line#*=} ;;
      name=*)      REC_NAME=${line#*=} ;;
      id=*)        REC_ID=${line#*=} ;;
      bundle=*)    REC_BUNDLE=${line#*=} ;;
      version=*)   REC_VERSION=${line#*=} ;;
      hash=*)      REC_HASH=${line#*=} ;;
    esac
  done < "$file"
  local now=$(boot_session)
  [[ -n $now && $boot == $now && -n $REC_PARTITION && -n $REC_HASH ]]
}
# The partition a record names, as it is called now: its diskNsM when it is attached (found
# by UUID), the record's own id for a folder (test mode). Returns 1 when it is not attached.
record_where() {
  if [[ $REC_PARTITION == folder:* ]]; then print -r -- $REC_ID; return 0; fi
  local id
  for id in $(efi_ids); do
    [[ ${(U)$(efi_field $id 'Disk / Partition UUID')} == ${(U)REC_PARTITION} ]] && { print -r -- $id; return 0; }
  done
  return 1
}
# The SHA-256 of the given files together.
files_hash() { /bin/cat -- "$@" 2>/dev/null | /usr/bin/shasum -a 256 | awk '{print $1}'; }
