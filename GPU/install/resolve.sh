#!/bin/zsh
# resolve.sh - lets DaVinci Resolve decode VP9 in WebM and Matroska (.webm, .mkv) files on the
# GPU, with the VP9 decoder plug-in (decoders.sh), and takes it off again. Resolve already
# decodes VP9 in MP4 on the GPU; for WebM and Matroska it uses its own software decoder,
# because those files carry no VP9 configuration record. See resolve/README.md.
#
#   install/resolve.sh check [--json]     look at this Mac; changes nothing, no sudo
#   sudo install/resolve.sh install       put the library in place and have Resolve load it
#   sudo install/resolve.sh uninstall     take both off again
#   install/resolve.sh --help
#
# Options:
#   --app PATH    the Resolve application (default /Applications/DaVinci Resolve/DaVinci
#                 Resolve.app)
#   --json        with check: print the result as one JSON object (for a front end)
#
# install copies resolve/build/vcnresolve.dylib to /Library/Application Support/RyzenStatus
# GPU/Resolve, adds one weak load command for it to the Intel part of Resolve's executable
# (in the free space after the existing ones; nothing else in the file moves) and signs
# Resolve again the way it is signed now (ad hoc). uninstall removes the command and signs
# Resolve again. Resolve must not be running for either. A Resolve update replaces the
# executable and with it the command: check then says so, and install puts it back, if the
# library knows the new version (it changes nothing in a Resolve it does not know).
#
# install writes down the SHA-256 of the library it put in place (installed-vcnresolve.txt,
# next to it). From then on a new install replaces the library, and uninstall removes it, only
# while its SHA-256 is that one: a file that changed since, or that something else put there, is
# left alone and named. A library installed by an earlier version of this script has no such
# line: it counts as ours while it is a plain file of root's that others cannot write.
#
# Run as root (sudo) in Terminal, the library and the two helpers (loadcmd, resolveprobe) are
# taken from a checked copy of the folder they were built in, never from the folder itself,
# which belongs to the user: the copy is made and checked against the folder's SHA256SUMS
# before anything in it runs. A build writes that list; a folder built before builds did has
# none, and is built again first.
#
# Exit status: 0 done, or check found it working; 1 error; 2 check found it not working or
# not installed; 64 wrong usage. check --json ends with 0.
emulate -L zsh
setopt no_unset

SELF_DIR=${0:A:h}
ROOT=${SELF_DIR:h}
source $SELF_DIR/common.zsh
SCRIPT=resolve.sh
BUILD=$ROOT/resolve/build
LIB_DIR=${VCNRESOLVE_LIB_DIR:-"/Library/Application Support/RyzenStatus GPU/Resolve"}
LIB_NAME=vcnresolve.dylib
APP="/Applications/DaVinci Resolve/DaVinci Resolve.app"
VP9_PLUGIN=/System/Library/Video/Plug-Ins/VP9VCNDecoder.bundle

show_help() { help_of "$SELF_DIR/resolve.sh"; }
usage_error() {
  print -r -u2 -- "resolve.sh: $1"
  print -r -u2 -- "usage: resolve.sh {check [--json] | install | uninstall} [--app PATH]"
  exit 64
}

CMD=${1:-}
(( $# )) && shift
JSON=0
while (( $# )); do
  case $1 in
    --app) (( $# >= 2 )) && [[ -n $2 ]] || usage_error "--app needs the path of Resolve's .app"
           APP=${2%/}
           shift ;;
    --json) JSON=1 ;;
    *) usage_error "unknown option '$1'" ;;
  esac
  shift
done
EXE=$APP/Contents/MacOS/Resolve
LIB=$LIB_DIR/$LIB_NAME
# A test (resolve/tests/install.sh) points LIB_DIR at a folder of its own and --app at a
# made-up application; then it runs without root.
TEST_MODE=0
[[ -n ${VCNRESOLVE_LIB_DIR:-} ]] && TEST_MODE=1

need_root() { # command
  (( TEST_MODE || EUID == 0 )) || { print -r -u2 -- "$1 must run as root: sudo install/$SCRIPT $1"; exit 1; }
}

lib_version() { # dylib
  [[ -f $1 ]] || return 0
  /usr/bin/otool -L "$1" 2>/dev/null | sed -n '2s/.*current version \([0-9.]*\).*/\1/p'
}
app_version() { /usr/bin/defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>/dev/null; }
app_id() { /usr/bin/defaults read "$APP/Contents/Info" CFBundleIdentifier 2>/dev/null; }
# The running Resolve processes of this application (its executable, not other copies).
resolve_pids() { /usr/bin/pgrep -f -x "$EXE.*" 2>/dev/null; }
loads_lib() { [[ -x $BUILD/loadcmd ]] && $BUILD/loadcmd check "$EXE" "$LIB" >/dev/null 2>&1; }

# ---- the library there is ours ----------------------------------------------------------------
# install writes down the SHA-256 of the library it put in place, in installed-vcnresolve.txt
# next to it. From then on the library is known by that hash: a file whose SHA-256 is not that
# one is neither replaced by install nor removed by uninstall. A library installed by an earlier
# version of this script has no such line; it counts as ours while it is a plain file of root's
# that others cannot write, and the next install writes the line.
LIB_RECORD=installed-vcnresolve.txt
# The owner the library and its line must have: root, or the user in test mode.
lib_owner() { if (( TEST_MODE )); then /usr/bin/id -un; else print -r -- root; fi; }
# True for a plain file (no link) of that owner that others cannot write.
lib_sound() { # file
  [[ -f $1 && ! -L $1 && $(/usr/bin/stat -f '%Su' "$1") == $(lib_owner) ]] || return 1
  (( (8#$(/usr/bin/stat -f '%Lp' "$1") & 8#022) == 0 ))
}
# Prints the SHA-256 written down for the library, or nothing.
lib_recorded_hash() {
  local file=$LIB_DIR/$LIB_RECORD line
  lib_sound "$file" || return 0
  while IFS= read -r line; do
    case $line in hash=*) print -r -- ${line#hash=} ;; esac
  done < "$file"
}
# Says whether the library in LIB_DIR is ours. Sets OURS to yes (its SHA-256 is the one written
# down), unrecorded (nothing was written down: a plain file of root's that others cannot
# write), no (a file is there that is not ours; OURS_WHY says why) or none (no file is there).
OURS="" OURS_WHY=""
lib_ours() {
  OURS="" OURS_WHY=""
  [[ -e $LIB || -L $LIB ]] || { OURS=none; return 0; }
  local recorded=$(lib_recorded_hash)
  if [[ -n $recorded ]]; then
    if [[ $(files_hash "$LIB") == $recorded ]]; then OURS=yes
    else OURS=no; OURS_WHY="its SHA-256 is not the one install wrote down for it: it changed since, or something else put a file there"; fi
  elif lib_sound "$LIB"; then
    OURS=unrecorded
  else
    OURS=no; OURS_WHY="it is not a plain file of $(lib_owner)'s that others cannot write"
  fi
}
# Writes the line with the SHA-256 of the library as it is now, under a name mktemp makes and
# in one move. Returns 1, after saying why, when it could not.
lib_record_write() {
  local file=$LIB_DIR/$LIB_RECORD tmp
  if [[ -d $file ]]; then
    print -r -u2 -- "note: $file is a folder, so the SHA-256 of the library was not written down"
    return 1
  fi
  tmp=$(/usr/bin/mktemp "$LIB_DIR/.vcnresolve.XXXXXX") || { print -r -u2 -- "note: could not make a temporary file in $LIB_DIR, so the SHA-256 of the library was not written down"; return 1; }
  RES_TMP=$tmp
  if ! { print -r -- "hash=$(files_hash "$LIB")" > "$tmp" && /bin/chmod 644 "$tmp" && /bin/mv -f "$tmp" "$file"; }; then
    print -r -u2 -- "note: could not write $file, so the SHA-256 of the library was not written down"
    return 1
  fi
  RES_TMP=""
}

RESULT=""
RESULT_OK=0
CAN_INSTALL=0
INSTALLED=0
look() {
  CAN_INSTALL=1
  local ver=$(lib_version $BUILD/$LIB_NAME)
  if [[ -z $ver || ! -x $BUILD/loadcmd || ! -x $BUILD/resolveprobe ]]; then
    add_check resolve-built "Library built" fail "$(pick "resolve/build is incomplete; build it with ./build.sh resolve" "$APP_DAMAGED")"
    CAN_INSTALL=0
  else
    add_check resolve-built "Library built" ok "vcnresolve $ver"
  fi
  if [[ ! -x $EXE || $(app_id) != com.blackmagic-design.DaVinciResolve* ]]; then
    add_check resolve-app "DaVinci Resolve" fail "not found at $APP"
    CAN_INSTALL=0
    RESULT="DaVinci Resolve not found at $APP"
    return
  fi
  add_check resolve-app "DaVinci Resolve" ok "$(app_version) at $APP"
  local probe
  if [[ -x $BUILD/resolveprobe ]]; then
    if probe=$($BUILD/resolveprobe "$EXE" 2>&1); then
      add_check resolve-known "Resolve version known" ok "$probe"
    else
      add_check resolve-known "Resolve version known" fail "the library was made for Resolve 21.2 and does not find its pieces in Resolve $(app_version) (${probe}), so it would leave Resolve unchanged. Update Resolve to 21.2 and run install again"
      CAN_INSTALL=0
    fi
  fi
  if [[ -d $VP9_PLUGIN ]]; then
    add_check resolve-decoder "VP9 decoder plug-in" ok "installed"
  else
    add_check resolve-decoder "VP9 decoder plug-in" warn "not installed: Resolve keeps its own decoder until it is ($(pick "'sudo install/decoders.sh install'" "Decoder plug-ins > Install in this window"))"
  fi
  local have=$(lib_version "$LIB")
  local in_exe=0
  loads_lib && in_exe=1
  lib_ours
  if [[ $OURS == no ]]; then
    add_check resolve-installed "Installed" fail "no: the file at $LIB is not ours, $OURS_WHY. install and uninstall leave it alone: look at the file and remove it by hand, then run install again, or uninstall"
    CAN_INSTALL=0
  elif [[ -n $have ]] && (( in_exe )); then
    INSTALLED=1
    if [[ -n $ver && $(files_hash "$LIB") != $(files_hash $BUILD/$LIB_NAME) ]]; then
      add_check resolve-installed "Installed" warn "vcnresolve $have, not this build ($ver): install again to update it"
    else
      add_check resolve-installed "Installed" ok "vcnresolve $have, loaded by Resolve's executable"
    fi
  elif [[ -n $have ]]; then
    add_check resolve-installed "Installed" warn "the library is there but Resolve's executable does not load it (an update of Resolve replaces it): install again"
  elif (( in_exe )); then
    add_check resolve-installed "Installed" warn "Resolve's executable names the library, which is missing (harmless: the load is weak): install again or uninstall"
  else
    add_check resolve-installed "Installed" warn "no"
  fi
  local pids=($(resolve_pids))
  if (( ${#pids} )) && (( INSTALLED )); then
    local mapped=0 p
    for p in $pids; do /usr/sbin/lsof -p $p 2>/dev/null | grep -qF "$LIB" && mapped=1; done
    if (( mapped )); then
      add_check resolve-running "Resolve running" ok "with the library loaded"
    else
      add_check resolve-running "Resolve running" warn "it was opened before the install: quit and open it again"
    fi
  fi
  if (( INSTALLED )); then
    if [[ ! -d $VP9_PLUGIN ]]; then
      RESULT="installed; it acts once the VP9 decoder plug-in is installed"
    else
      RESULT="installed: Resolve decodes VP9 in WebM and Matroska with the GPU"
      RESULT_OK=1
    fi
  elif (( CAN_INSTALL )); then
    RESULT="not installed; $(pick "'sudo install/resolve.sh install'" "Install in this window") adds it"
  else
    RESULT="cannot be installed: see the lines above"
  fi
}

check_json() {
  print -rn -- "{\"canInstall\":$( (( CAN_INSTALL )) && echo true || echo false),"
  print -rn -- "\"installed\":$( (( INSTALLED )) && echo true || echo false),"
  print -rn -- "\"version\":\"$(jesc "$(lib_version $BUILD/$LIB_NAME)")\",\"resolve\":\"$(jesc "$(app_version)")\","
  print -rn -- "\"result\":\"$(jesc "$RESULT")\",\"checks\":[${(j:,:)CHECKS}]}"
  print
}

do_check() {
  look
  if (( JSON )); then
    check_json
    return 0
  fi
  local json_to=$(check_json_to)
  [[ -n $json_to ]] && check_json > "$json_to"
  print -rl -- "${CHECK_LINES[@]}"
  print -r -- "Result: $RESULT"
  (( RESULT_OK )) && return 0
  return 2
}

# Signs Resolve again, ad hoc as Blackmagic's download is, keeping its identifier,
# entitlements and flags, and checks the result.
resign() {
  print -r -- "Signing Resolve again (ad hoc; this reads the whole application, a minute or so)..."
  /usr/bin/codesign -f -s - --preserve-metadata=identifier,entitlements,flags "$APP" 2>&1 | grep -v "replacing existing signature" >&2
  /usr/bin/codesign --verify "$APP" 2>&1 >&2
}

not_running() { # command
  local pids=($(resolve_pids))
  (( ${#pids} )) || return 0
  print -r -u2 -- "Resolve is running (process ${(j:, :)pids}): quit it, then run $1 again. Nothing was changed."
  exit 1
}

do_install() {
  need_root install
  look
  if (( ! CAN_INSTALL )); then
    print -r -u2 -- "Not installed; nothing was changed:"
    print -rl -u2 -- "${CHECK_LINES[@]}"
    exit 1
  fi
  not_running install
  # The library first: the executable then names a file that is already there. The folder of
  # the library is root's before anything is written in it, and it is not a link.
  /bin/mkdir -p "$LIB_DIR" || exit 1
  if [[ -L $LIB_DIR ]]; then
    print -r -u2 -- "$LIB_DIR is a link. Nothing was changed: remove the link by hand, then run install again."
    exit 1
  fi
  if (( ! TEST_MODE )); then
    /usr/sbin/chown root:wheel "$LIB_DIR" || exit 1
    /bin/chmod 755 "$LIB_DIR" || exit 1
  fi
  # The copy is made under a name only this run knows: mktemp makes the file itself, in the
  # folder of the library, so nobody can put a file of that name there first.
  local tmp=$(/usr/bin/mktemp "$LIB_DIR/.vcnresolve.XXXXXX") ||
    { print -r -u2 -- "Could not make a temporary file in $LIB_DIR. Nothing was changed."; exit 1; }
  RES_TMP=$tmp
  if ! { /bin/cp -f "$BUILD/$LIB_NAME" "$tmp" && /bin/chmod 755 "$tmp" && /bin/mv -f "$tmp" "$LIB"; }; then
    print -r -u2 -- "Could not put the library in $LIB_DIR. Nothing was changed."
    exit 1
  fi
  RES_TMP=""
  print -r -- "Copied vcnresolve $(lib_version "$LIB") to $LIB_DIR."
  if ! lib_record_write; then
    print -r -u2 -- "Until the next install does, uninstall takes the library for ours only while nobody else can have changed it."
  fi
  if loads_lib; then
    print -r -- "Resolve's executable already loads it."
  else
    $BUILD/loadcmd add "$EXE" "$LIB" || exit 1
    if ! resign; then
      print -r -u2 -- "Signing failed: taking the load command off again."
      $BUILD/loadcmd remove "$EXE" "$LIB"
      resign
      exit 1
    fi
    print -r -- "Resolve's executable now loads it."
  fi
  print -r -- "Done. Open Resolve: VP9 in .webm and .mkv files now decodes on the GPU."
  print -r -- "'install/resolve.sh check' tells you in one line whether it works."
}

do_uninstall() {
  need_root uninstall
  lib_ours
  if [[ $OURS == no ]]; then
    print -r -u2 -- "Not uninstalled; nothing was changed: the file at $LIB is not ours, $OURS_WHY."
    print -r -u2 -- "uninstall and install leave it alone: look at the file and remove it by hand, then run uninstall again."
    exit 1
  fi
  if [[ -x $EXE ]] && loads_lib; then
    not_running uninstall
    $BUILD/loadcmd remove "$EXE" "$LIB" || exit 1
    resign || exit 1
    print -r -- "Resolve's executable no longer loads the library."
  fi
  if [[ -e $LIB ]]; then
    /bin/rm -f "$LIB" && print -r -- "Removed $LIB."
  fi
  /bin/rm -f "$LIB_DIR/$LIB_RECORD"
  [[ -d $LIB_DIR ]] && /bin/rmdir "$LIB_DIR" 2>/dev/null
  print -r -- "Done."
}

# As root, outside the app, the library and the two helpers are taken from a checked copy of
# resolve/build (stage_build, common.zsh), never from the folder itself, which belongs to
# the user. The copy is removed when the script ends.
take_build() {
  (( ! IN_APP && EUID == 0 )) || return 0
  stage_build "$BUILD" && BUILD=$STAGE_DIR || stage_stop resolve.sh
}
# RES_TMP names the temporary copy of the library while install makes it, so that the traps
# can remove it when the script ends before it is moved into place.
RES_TMP=""
res_cleanup() {
  [[ -z $RES_TMP ]] || /bin/rm -f -- "$RES_TMP"
  RES_TMP=""
  stage_cleanup
}
trap res_cleanup EXIT
trap 'res_cleanup; exit 130' INT TERM HUP

case "$CMD" in
  check)     take_build; do_check ;;
  install)   take_build; do_install ;;
  uninstall) take_build; do_uninstall ;;
  -h|--help|help) show_help ;;
  "") usage_error "no command given" ;;
  *) usage_error "unknown command '$CMD'" ;;
esac
