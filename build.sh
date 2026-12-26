#!/bin/zsh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 RyzenStatus

# Builds RyzenStatus, assembles the .app bundle, signs it and (with --install)
# installs it into /Applications.
#
# The bundle is staged in a temporary directory outside ~/Documents: folders synced
# by File Provider gain xattrs (com.apple.provenance etc.) that invalidate codesign.
set -euo pipefail
cd "$(dirname "$0")"

# Flags: --dev builds the local-only "RyzenStatus (Developer)" variant (its own
# bundle id, so it coexists with the official app); --install puts it in /Applications.
DEV=0
INSTALL=0
TEST=0
for arg in "$@"; do
    case "$arg" in
        --dev)     DEV=1 ;;
        --install) INSTALL=1 ;;
        --test)    TEST=1 ;;
    esac
done

if ! command -v swiftc >/dev/null 2>&1; then
    echo "Error: swiftc is not installed or not in PATH."
    exit 1
fi

if (( DEV )); then
    APP_NAME="RyzenStatus (Developer)"
    EXECUTABLE="RyzenStatusDeveloper"
else
    APP_NAME="RyzenStatus"
    EXECUTABLE="RyzenStatus"
fi
TARGET="x86_64-apple-macosx14.0"
ENTITLEMENTS="Resources/ZenStatus.entitlements"
FINDER_EXTENSION="RyzenStatusNewFile"
FINDER_EXTENSION_ENTITLEMENTS="Resources/FinderNewFileExtension/Entitlements.plist"
# A self-signed code signing identity for local builds. To use your own instead of
# the default name, set RYZENSTATUS_SIGN_IDENTITY or, for every checkout of this
# clone, `git config ryzenstatus.signIdentity "<identity name>"`.
LEGACY_IDENTITY="${RYZENSTATUS_SIGN_IDENTITY:-$(git config --get ryzenstatus.signIdentity 2>/dev/null || true)}"
LEGACY_IDENTITY="${LEGACY_IDENTITY:-RyzenStatus Utils Signing}"

# Optional command run once before anything is signed, for example to unlock the
# keychain that holds the identity above (a keychain outside the login one starts
# locked after a restart, and codesign then asks for its password in a dialog).
# Set RYZENSTATUS_PRE_SIGN_HOOK or `git config ryzenstatus.preSignHook "<path>"`.
# A failing hook only prints a warning: signing then behaves as without it.
PRE_SIGN_HOOK="${RYZENSTATUS_PRE_SIGN_HOOK:-$(git config --get ryzenstatus.preSignHook 2>/dev/null || true)}"
if (( ! TEST )) && [[ -n "$PRE_SIGN_HOOK" ]]; then
    if [[ -x "$PRE_SIGN_HOOK" ]]; then
        "$PRE_SIGN_HOOK" || echo "warning: pre-sign hook failed: $PRE_SIGN_HOOK" >&2
    else
        echo "warning: pre-sign hook is not an executable file: $PRE_SIGN_HOOK" >&2
    fi
fi

developer_id_identity() {
    security find-identity -v -p codesigning 2>/dev/null \
        | grep 'Developer ID Application' \
        | head -1 \
        | sed -E 's/.*"(.*)".*/\1/' || true
}

finalize_installed_bundle_after_child() {
    local bundle="$1"
    local devid
    devid="$(developer_id_identity)"

    echo "▸ Finalizing installed signature…"
    sleep 3
    local library
    for library in "$bundle"/Contents/Frameworks/*.dylib(N); do
        if [[ -n "$devid" ]]; then
            /usr/bin/codesign --force --strip-disallowed-xattrs --options runtime --timestamp --sign "$devid" "$library"
        elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
            /usr/bin/codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$library"
        else
            /usr/bin/codesign --force --strip-disallowed-xattrs --sign - "$library"
        fi
    done
    for library in "$bundle"/Contents/PlugIns/*.appex(N); do
        if [[ -n "$devid" ]]; then
            /usr/bin/codesign --force --strip-disallowed-xattrs --options runtime --timestamp \
                --entitlements "$FINDER_EXTENSION_ENTITLEMENTS" --sign "$devid" "$library"
        elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
            /usr/bin/codesign --force --strip-disallowed-xattrs \
                --entitlements "$FINDER_EXTENSION_ENTITLEMENTS" --sign "$LEGACY_IDENTITY" "$library"
        else
            /usr/bin/codesign --force --strip-disallowed-xattrs \
                --entitlements "$FINDER_EXTENSION_ENTITLEMENTS" --sign - "$library"
        fi
    done
    if [[ -n "$devid" ]]; then
        /usr/bin/codesign --force --strip-disallowed-xattrs --options runtime --timestamp \
            --entitlements "$ENTITLEMENTS" --sign "$devid" "$bundle"
    elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
        /usr/bin/codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$bundle"
    else
        /usr/bin/codesign --force --strip-disallowed-xattrs --entitlements "$ENTITLEMENTS" --sign - "$bundle"
    fi
    /usr/bin/codesign --verify --deep --strict "$bundle"
    echo "✓ Signature ready: $bundle"
}

if (( INSTALL && ! TEST )) && [[ "${RYZENSTATUS_INSTALL_CHILD:-0}" != "1" ]]; then
    child_status=0
    RYZENSTATUS_INSTALL_CHILD=1 "$0" "$@" || child_status=$?
    if (( child_status != 0 )); then
        exit "$child_status"
    fi
    finalize_installed_bundle_after_child "/Applications/$APP_NAME.app"
    exit 0
fi

# Prefer the macOS 26 SDK when present: the 27 SDK turns SwiftUI property wrappers
# into macros (SwiftUIMacros plugin) that the Command Line Tools cannot load yet.
PINNED_SDK=$(xcrun --sdk macosx --show-sdk-path)
if [[ -d "$PINNED_SDK" ]]; then
    SDK="$PINNED_SDK"
else
    SDK="$(xcrun --show-sdk-path)"
fi
if [[ -z "$SDK" || ! -d "$SDK" ]]; then
    echo "Error: no macOS SDK found (xcrun --show-sdk-path)." >&2
    exit 1
fi
# Apple's clang through xcrun, not whichever clang is first on PATH.
CLANG=(xcrun --sdk macosx clang)
COVER_HELPER_FLAGS=(-fobjc-arc -O2 -Wall -Werror -mmacosx-version-min=14.0 -isysroot "$SDK")

# --test: compile and run the standalone unit tests (pure helpers only: metrics,
# Homebrew parsing, defaults, localization contracts; no app, no UI, no IOKit),
# then exit. Fast and deterministic; no XCTest needed.
#
# The list also carries the cleaner's automatic pass (CleanerScheduler plus the
# cleaner type and the shell/notification helpers it drives), because its
# decisions — when a missed run arms, what it leaves unchecked, what the
# outcome says — are pinned by these tests. The panel's close policy joins it
# for the same reason: which state keeps the popover open is a rule, not a
# drawing. `InstalledApps` comes along for the uninstaller's selection gate,
# which decides what a picker may offer. No second harness is involved.
if (( TEST )); then
    echo "▸ Building & running unit tests against $(basename "$SDK")…"
    mkdir -p build
    # Tests must not destroy a staged app, QA logs or another runner's output.
    rm -f build/metrics-tests
    # The whole module (minus the app entry point) so the harness can never go
    # stale when a helper gains a dependency. A hand-kept list drifted here.
    # The Now Playing cover helper must keep compiling, even here.
    "${CLANG[@]}" "${COVER_HELPER_FLAGS[@]}" -fsyntax-only Sources/NowPlayingCover/NowPlayingCover.m
    swiftc -Onone -num-threads 8 -target "$TARGET" -sdk "$SDK" \
        $(find Sources/RyzenStatus -name '*.swift' ! -name main.swift | sort) \
        Sources/FinderNewFileExtension/FinderNewFileExtension.swift \
        Tests/Suites/*.swift \
        Tests/HardwareLayerTests.swift \
        Tests/IslandPanelTests.swift \
        Tests/DashboardMetricsTests.swift \
        Tests/MetricsTests.swift \
        -o build/metrics-tests
    ./build/metrics-tests
    exit $?
fi

echo "▸ Compiling (release) against $(basename "$SDK") using 8 threads…"
mkdir -p build
rm -f "build/$EXECUTABLE"
SWIFT_FLAGS=(-O -num-threads 8 -target "$TARGET" -sdk "$SDK")
if (( DEV )); then
    SWIFT_FLAGS+=(-DDEBUG)
else
    # Release links drop code and data nothing references, as Xcode's
    # release configuration does. Swift metadata, protocol conformances and
    # Objective-C classes stay, so lookups by name keep working.
    SWIFT_FLAGS+=(-Xlinker -dead_strip)
fi
swiftc "${SWIFT_FLAGS[@]}" \
    Sources/RyzenStatus/**/*.swift \
    -o "build/$EXECUTABLE"

if (( ! DEV )); then
    # The local symbol table is more than half of the binary and nothing
    # reads it at run time (every dlsym lookup is for a system symbol). It
    # goes into a dSYM next to the build for symbolicating crash reports,
    # and out of the shipped executable.
    echo "▸ Stripping local symbols (dSYM kept in build/)…"
    rm -rf "build/$EXECUTABLE.dSYM"
    dsymutil "build/$EXECUTABLE" -o "build/$EXECUTABLE.dSYM" 2>/dev/null \
        || echo "  dsymutil failed; continuing without a dSYM"
    strip -x "build/$EXECUTABLE"
fi

# Now Playing covers on macOS 15.4+: a small library /usr/bin/perl loads (see
# Sources/NowPlayingCover). Both architectures when the toolchain has arm64,
# because perl runs natively even when the app runs under Rosetta.
echo "▸ Compiling the Now Playing cover helper…"
rm -f build/NowPlayingCover.dylib
COVER_HELPER_ARCHS=(-arch x86_64)
if print 'int main(void) { return 0; }' | "${CLANG[@]}" -arch arm64 -isysroot "$SDK" -x c -c - -o /dev/null 2>/dev/null; then
    COVER_HELPER_ARCHS+=(-arch arm64)
fi
"${CLANG[@]}" "${COVER_HELPER_FLAGS[@]}" -dynamiclib "${COVER_HELPER_ARCHS[@]}" -framework Foundation \
    -install_name @rpath/NowPlayingCover.dylib \
    Sources/NowPlayingCover/NowPlayingCover.m -o build/NowPlayingCover.dylib

# The New File menu of the Finder lives in an extension of its own, which macOS
# only loads sandboxed and only from inside the app.
echo "▸ Compiling the Finder extension…"
rm -f "build/$FINDER_EXTENSION"
FINDER_EXTENSION_FLAGS=(-O -target "$TARGET" -sdk "$SDK")
(( DEV )) && FINDER_EXTENSION_FLAGS+=(-DDEBUG)
swiftc "${FINDER_EXTENSION_FLAGS[@]}" -parse-as-library -application-extension -emit-executable \
    Sources/FinderNewFileExtension/FinderNewFileExtension.swift \
    Sources/RyzenStatus/Core/FinderNewFileSupport.swift \
    Sources/RyzenStatus/Core/FinderNewFileStrings.swift \
    -framework AppKit -framework FinderSync -Xlinker -e -Xlinker _NSExtensionMain \
    -o "build/$FINDER_EXTENSION"
(( DEV )) || strip -x "build/$FINDER_EXTENSION"

echo "▸ Assembling and signing bundle…"
STAGE_ROOT="$(mktemp -d)"
STAGE="$STAGE_ROOT/$APP_NAME.app"
# remove the mktemp staging bundle on exit — every build used to
# leave a full signed .app behind in $TMPDIR until the OS purged it.
trap 'rm -rf "$STAGE_ROOT"' EXIT
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" "$STAGE/Contents/Frameworks"
cp "build/$EXECUTABLE" "$STAGE/Contents/MacOS/$EXECUTABLE"
cp build/NowPlayingCover.dylib "$STAGE/Contents/Frameworks/NowPlayingCover.dylib"
cp Resources/Info.plist "$STAGE/Contents/Info.plist"
cp CHANGELOG.md "$STAGE/Contents/Resources/CHANGELOG.md"
for lproj in Resources/*.lproj(N); do
    cp -R "$lproj" "$STAGE/Contents/Resources/"
done
cp -R Resources/FinderNewFileTemplates "$STAGE/Contents/Resources/"
APPEX="$STAGE/Contents/PlugIns/$FINDER_EXTENSION.appex"
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp "build/$FINDER_EXTENSION" "$APPEX/Contents/MacOS/$FINDER_EXTENSION"
cp Resources/FinderNewFileExtension/Info.plist "$APPEX/Contents/Info.plist"
cp -R Resources/FinderNewFileExtension/*.lproj "$APPEX/Contents/Resources/"
for key in CFBundleShortVersionString CFBundleVersion; do
    /usr/libexec/PlistBuddy -c "Set :$key $(/usr/libexec/PlistBuddy -c "Print :$key" Resources/Info.plist)" "$APPEX/Contents/Info.plist"
done
if (( DEV )); then
    # A distinct identity so the Developer build installs and runs next to the
    # official app, with its own permissions, preferences and login item.
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.ryzenstatus.utils.dev" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName RyzenStatus (Developer)" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName RyzenStatus (Developer)" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $EXECUTABLE" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLName com.ryzenstatus.utils.dev.finder-new-file" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 ryzenstatus-dev-new-file" "$STAGE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.ryzenstatus.utils.dev.finder-new-file" "$APPEX/Contents/Info.plist"
    # Stamp the source commit + build time so the running dev app shows (in About)
    # exactly which code it was compiled from. Lets you verify it matches HEAD before
    # testing, instead of unknowingly running a stale build. Dev-only; never shipped.
    SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
    [[ -n "$(git status --porcelain 2>/dev/null)" ]] && SHA="$SHA-dirty"
    /usr/libexec/PlistBuddy -c "Add :RyzenStatusBuildCommit string '$SHA · $(date '+%Y-%m-%d %H:%M')'" "$STAGE/Contents/Info.plist"
    echo "  stamped dev build: $SHA"
fi
printf 'APPL????' > "$STAGE/Contents/PkgInfo"
# The finished artwork: the app icon, the menu bar glyph (1x and 2x) and the mark.
cp Resources/Brand/* "$STAGE/Contents/Resources/"
# And beside the plain binary, which looks for them there: build/RyzenStatus --selftest.
cp Resources/Brand/MenuBarIcon.png Resources/Brand/MenuBarIcon@2x.png Resources/Brand/BrandMark.png build/
if [[ -f Resources/Gifs/dockPreview.gif ]]; then
    mkdir -p "$STAGE/Contents/Resources/Gifs"
    cp Resources/Gifs/dockPreview.gif "$STAGE/Contents/Resources/Gifs/"
fi
if [[ -d Resources/Images ]]; then
    mkdir -p "$STAGE/Contents/Resources/Images"
    cp -R Resources/Images/* "$STAGE/Contents/Resources/Images/"
fi
if [[ -d Resources/Sounds ]]; then
    mkdir -p "$STAGE/Contents/Resources/Sounds"
    cp -R Resources/Sounds/* "$STAGE/Contents/Resources/Sounds/"
fi
xattr -c -r "$STAGE" 2>/dev/null || true

# Signing, in order of preference:
#   1. Developer ID Application — the real, Apple-issued identity used for
#      notarized releases. Signed with the hardened runtime (required for
#      notarization), the app's entitlements and a secure timestamp. Gives a
#      stable, team-based designated requirement, so permissions persist across
#      updates AND Gatekeeper shows no "unverified developer" warning.
#   2. "RyzenStatus Utils Signing", or the identity named in
#      RYZENSTATUS_SIGN_IDENTITY or ryzenstatus.signIdentity — a stable
#      self-signed identity, so contributors without a Developer ID still get a
#      constant designated requirement across their local builds and macOS keeps
#      the permissions they granted.
#   3. Ad-hoc — fresh clone with no identity at all.
DEVID="$(developer_id_identity)"
codesign_target() {
    local target="$1"
    if [[ -n "$DEVID" ]]; then
        codesign --force --strip-disallowed-xattrs --options runtime --timestamp \
            --entitlements "$ENTITLEMENTS" --sign "$DEVID" "$target"
    elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
        codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$target"
    else
        codesign --force --strip-disallowed-xattrs --entitlements "$ENTITLEMENTS" --sign - "$target"
    fi
}

# Nested code is signed before the bundle, with the same identity and no
# entitlements (a library has no use for them).
codesign_library() {
    local target="$1"
    if [[ -n "$DEVID" ]]; then
        codesign --force --strip-disallowed-xattrs --options runtime --timestamp --sign "$DEVID" "$target"
    elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
        codesign --force --strip-disallowed-xattrs --sign "$LEGACY_IDENTITY" "$target"
    else
        codesign --force --strip-disallowed-xattrs --sign - "$target"
    fi
}

# An extension without its own sandbox entitlement is refused by macOS, so it
# keeps it whatever the identity.
codesign_extension() {
    local target="$1"
    if [[ -n "$DEVID" ]]; then
        codesign --force --strip-disallowed-xattrs --options runtime --timestamp \
            --entitlements "$FINDER_EXTENSION_ENTITLEMENTS" --sign "$DEVID" "$target"
    elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
        codesign --force --strip-disallowed-xattrs --entitlements "$FINDER_EXTENSION_ENTITLEMENTS" --sign "$LEGACY_IDENTITY" "$target"
    else
        codesign --force --strip-disallowed-xattrs --entitlements "$FINDER_EXTENSION_ENTITLEMENTS" --sign - "$target"
    fi
}

sign_libraries() {
    local bundle="$1"
    local library
    for library in "$bundle"/Contents/Frameworks/*.dylib(N); do
        codesign_library "$library"
    done
    for library in "$bundle"/Contents/PlugIns/*.appex(N); do
        codesign_extension "$library"
    done
}

sign_bundle() {
    local bundle="$1"
    local executable="$bundle/Contents/MacOS/$EXECUTABLE"

    if [[ -n "$DEVID" ]]; then
        echo "  signing with Developer ID (hardened runtime): $DEVID"
    elif security find-identity -p codesigning 2>/dev/null | grep -q "$LEGACY_IDENTITY"; then
        echo "  signing with legacy self-signed identity: $LEGACY_IDENTITY"
    else
        echo "  signing ad-hoc (no identity installed — run Tools/setup-signing.sh)"
    fi
    sign_libraries "$bundle"
    codesign_target "$bundle"

    # If local filesystem metadata invalidates the first signature, sign once
    # more. The installed Developer bundle is signed again after the final copy.
    if ! codesign --verify --deep --strict "$bundle" >/dev/null 2>&1; then
        echo "  re-signing after filesystem metadata settled"
        xattr -c -r "$bundle" 2>/dev/null || true
        sign_libraries "$bundle"
        codesign_target "$bundle"
    fi
    [[ -f "$executable" ]] && codesign --verify --strict "$executable"
    codesign --verify --deep --strict "$bundle"
}

sign_installed_bundle() {
    local bundle="$1"
    wait_for_install_metadata "$bundle"
    sign_bundle "$bundle"
}

sign_bundle "$STAGE"

process_is_running() {
    local proc="$1"
    if (( ${#proc} > 15 )); then
        pgrep -f "/Contents/MacOS/$proc" >/dev/null 2>&1
    else
        pgrep -x "$proc" >/dev/null 2>&1
    fi
}

stop_process() {
    local proc="$1"
    if (( ${#proc} > 15 )); then
        pkill -f "/Contents/MacOS/$proc" 2>/dev/null || true
    else
        pkill -x "$proc" 2>/dev/null || true
    fi
    for _ in {1..50}; do
        if ! process_is_running "$proc"; then
            return 0
        fi
        sleep 0.1
    done
    echo "✗ $proc is still running — quit it and retry" >&2
    return 1
}

wait_for_install_metadata() {
    local bundle="$1"
    local missing
    for _ in {1..50}; do
        missing=0
        while IFS= read -r file; do
            if ! xattr -p com.apple.provenance "$file" >/dev/null 2>&1; then
                missing=1
                break
            fi
        done < <(find "$bundle/Contents" -type f ! -path "*/_CodeSignature/*")
        if (( missing == 0 )); then
            return 0
        fi
        sleep 0.1
    done
}

mkdir -p "build/stage"
BUILD_STAGE="build/stage/$APP_NAME.app"
rm -rf "$BUILD_STAGE"
ditto --noextattr --noqtn "$STAGE" "$BUILD_STAGE"
xattr -c -r "$BUILD_STAGE" 2>/dev/null || true
if ! codesign --verify --deep --strict "$BUILD_STAGE" >/dev/null 2>&1; then
    # The subshell's true takes the status out of the pipeline: grep -q exits at
    # the first match and the listing is far more than a pipe buffer, so xattr
    # would die of the SIGPIPE after it and pipefail would lose the match. A
    # capture into a variable does not help: the print feeding grep then dies
    # of the same SIGPIPE.
    if ( xattr -lr "$BUILD_STAGE" 2>/dev/null; true ) | grep -Eq 'com\.apple\.(FinderInfo|ResourceFork|provenance|fileprovider)'; then
        echo "  build/stage copy has local filesystem metadata; temp bundle was verified"
    else
        codesign --verify --deep --strict "$BUILD_STAGE"
    fi
fi
echo "✓ Bundle ready: $BUILD_STAGE"

if (( INSTALL )); then
    if [[ -n "${RYZENSTATUS_TEAM_ID:-}" ]]; then
        ACTUAL_TEAM=$(codesign -dvv "$BUILD_STAGE" 2>&1 | grep "TeamIdentifier=" | cut -d= -f2 || true)
        if [[ "$ACTUAL_TEAM" != "$RYZENSTATUS_TEAM_ID" ]]; then
            echo "Error: Team ID mismatch. Expected $RYZENSTATUS_TEAM_ID, got $ACTUAL_TEAM. Aborting install."
            exit 1
        fi
    fi
    echo "▸ Installing into /Applications…"
    stop_process "$EXECUTABLE"
    # Remove the pre-rename apps so two menu bar items never coexist. Same bundle
    # id, so macOS keeps the granted permissions for the new bundle. The
    # Developer variant coexists with the official app by design, and
    # "RyzenStatus" is the official app's own name now: it removes nothing.
    (( DEV )) || for legacy in "RyzenStatus:RyzenStatus" "RyzenStatus Utils:RyzenStatusUtils"; do
        name="${legacy%%:*}"; proc="${legacy##*:}"
        if [[ -d "/Applications/$name.app" ]]; then
            stop_process "$proc"
            rm -rf "/Applications/$name.app"
            echo "  (legacy $name.app removed)"
        fi
    done
    INSTALL_DEST="/Applications/$APP_NAME.app"
    rm -rf "$INSTALL_DEST"
    ditto --noextattr --noqtn "$STAGE" "$INSTALL_DEST"
    sign_installed_bundle "$INSTALL_DEST"
    echo "✓ Installed: $INSTALL_DEST"
fi
