#!/bin/zsh
# install.sh - runs install/resolve.sh check, install and uninstall on a made-up Resolve
# application in a temporary folder (no root, nothing outside that folder changes).
#   resolve/tests/install.sh
emulate -L zsh
setopt no_unset
HERE=${0:A:h}
R=${HERE:h}
SH=${R:h}/install/resolve.sh
T=$(mktemp -d -t vcnresolve-install)
trap '/bin/rm -rf "$T"' EXIT
fails=0
ok() { print -r -- "ok    $1"; }
bad() { print -r -- "FAIL  $1"; fails=$((fails + 1)); }
APP="$T/DaVinci Resolve.app"
mkdir -p "$APP/Contents/MacOS"
/usr/bin/plutil -create xml1 "$APP/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string com.blackmagic-design.DaVinciResolve "$APP/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string 21.2.0 "$APP/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleExecutable -string Resolve "$APP/Contents/Info.plist"
xcrun clang -arch x86_64 -arch arm64 -Wl,-headerpad,0x1000 -O1 $HERE/fakeresolve.c -o "$APP/Contents/MacOS/Resolve" 2>/dev/null ||
  xcrun clang -arch x86_64 -Wl,-headerpad,0x1000 -O1 $HERE/fakeresolve.c -o "$APP/Contents/MacOS/Resolve"
/usr/bin/codesign -f -s - "$APP" 2>/dev/null
export VCNRESOLVE_LIB_DIR="$T/lib dir"
LIB="$VCNRESOLVE_LIB_DIR/vcnresolve.dylib"

out=$(zsh $SH check --app "$APP"); rc=$?
[[ $rc == 2 && $out == *"Result: not installed"* ]] && ok "check before install: not installed" || bad "check before: $rc $out"
out=$(zsh $SH check --app "$APP" --json)
[[ $out == *'"canInstall":true'* && $out == *'"installed":false'* ]] && ok "check --json" || bad "json: $out"
out=$(zsh $SH install --app "$APP" 2>&1); rc=$?
[[ $rc == 0 && -f $LIB ]] && ok "install" || bad "install: $rc $out"
$R/build/loadcmd check "$APP/Contents/MacOS/Resolve" "$LIB" && ok "the executable loads the library" || bad "no load command"
/usr/bin/codesign --verify "$APP" 2>/dev/null && ok "the application's signature is valid" || bad "signature"
out=$(zsh $SH check --app "$APP"); rc=$?
[[ $out == *"Installed: vcnresolve"* ]] && ok "check after install sees it" || bad "check after: $out"
run=$(arch -x86_64 "$APP/Contents/MacOS/Resolve" 2>&1)
[[ $run == "fake resolve ran" ]] && ok "the made-up Resolve runs" || bad "run: $run"
loaded=$(DYLD_PRINT_LIBRARIES=1 arch -x86_64 "$APP/Contents/MacOS/Resolve" 2>&1 | grep -c "vcnresolve.dylib" || true)
(( loaded >= 1 )) && ok "with the library loaded" || bad "library not loaded"
out=$(zsh $SH install --app "$APP" 2>&1); rc=$?
[[ $rc == 0 && $out == *"already loads it"* ]] && ok "second install changes nothing in the executable" || bad "second install: $out"
n=$(otool -arch x86_64 -l "$APP/Contents/MacOS/Resolve" | grep -c "vcnresolve.dylib" || true)
[[ $n == 1 ]] && ok "one load command" || bad "load commands: $n"
# a newer library stays; --allow-older puts this one back
print 'int vcn_other;' > $T/other.c
xcrun clang -arch x86_64 -dynamiclib -current_version 99.10.0 -install_name "$LIB" $T/other.c -o $T/newer.dylib && cp $T/newer.dylib "$LIB"
out=$(zsh $SH install --app "$APP" 2>&1); rc=$?
[[ $rc == 0 && $out == *"Kept vcnresolve 99.10.0, which is newer"* ]] && cmp -s $T/newer.dylib "$LIB" && ok "a newer library stays" || bad "newer: $rc $out"
[[ $(zsh $SH check --app "$APP") == *"newer than this package's"* ]] && ok "check says it is newer" || bad "check newer"
out=$(zsh $SH install --allow-older --app "$APP" 2>&1); rc=$?
[[ $rc == 0 ]] && ! cmp -s $T/newer.dylib "$LIB" && ok "--allow-older replaces it" || bad "--allow-older: $rc $out"
out=$(zsh $SH uninstall --app "$APP" 2>&1); rc=$?
[[ $rc == 0 && ! -e $LIB && ! -d $VCNRESOLVE_LIB_DIR ]] && ok "uninstall removes the library and its folder" || bad "uninstall: $rc $out"
$R/build/loadcmd check "$APP/Contents/MacOS/Resolve" "$LIB" && bad "load command left" || ok "load command gone"
/usr/bin/codesign --verify "$APP" 2>/dev/null && ok "signature valid after uninstall" || bad "signature after uninstall"
out=$(zsh $SH uninstall --app "$APP" 2>&1); rc=$?
[[ $rc == 0 ]] && ok "second uninstall is harmless" || bad "second uninstall: $out"
out=$(zsh $SH install --app "$T/nothing.app" 2>&1); rc=$?
[[ $rc == 1 && $out == *"not found"* ]] && ok "install refuses a missing Resolve" || bad "missing app: $rc $out"
# A Resolve the library does not know: the patterns are not there.
cp /usr/bin/true "$APP/Contents/MacOS/Resolve" 2>/dev/null
out=$(zsh $SH install --app "$APP" 2>&1); rc=$?
[[ $rc == 1 && $out == *"does not find its pieces in Resolve"* ]] && ok "install refuses a Resolve it does not know" || bad "unknown: $rc $out"
zsh $SH bogus >/dev/null 2>&1; [[ $? == 64 ]] && ok "unknown command: 64" || bad "usage status"
(( fails )) && { print -r -- "install tests: $fails failed"; exit 1; }
print -r -- "install tests: all passed"
