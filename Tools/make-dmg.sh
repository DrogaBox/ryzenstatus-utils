#!/bin/zsh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 RyzenStatus

# Packages the built app into a styled, distributable DMG
# (dist/RyzenStatus-<version>.dmg): a window with the app icon, an arrow and
# the Applications folder for drag-and-drop install, the kexts for OpenCore, a
# short README and, in its own folder, the "RyzenStatus GPU" installer with the
# GPU parts inside it. Run ./build.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="RyzenStatus"
APP="build/stage/$APP_NAME.app"
VOLUME="$APP_NAME"
# The GPU installer. It never sits at the top of the DMG: the in-app updater of
# 1.85.0 and older copies the first .app it finds there, and "RyzenStatus GPU.app"
# sorts before "RyzenStatus.app". GPU_FOLDER is written here only.
GPU_FOLDER="GPU RX 6000"
GPU_APP_NAME="RyzenStatus GPU"
GPU_APP_BUILD="GPU/installer/build/$GPU_APP_NAME.app"
GPU_ZIP="ReleaseAssets/GPU-Package.zip"
# SHA-256 of the SHA256SUMS inside GPU_ZIP, which lists every file of the parts.
# Tools/build-gpu-assets.sh prints it; refresh it in the same commit as the zip.
# The zip's own hash is not pinned: ditto stores modification times, so the same
# files give another zip (the same lesson as the kext zip below).
GPU_PAYLOAD_SUMS_SHA256="7f6bb8620c28370f2e16bbbfeb90dac70541c49e9ecea700cb3d24c9f1fef57e"
STAGING=""
WORK=""
MOUNT=""
KEXT_TEMP=""
GPU_TEMP=""

cleanup() {
    if [[ -n "$MOUNT" ]]; then
        hdiutil detach "$MOUNT" -quiet 2>/dev/null \
            || hdiutil detach "$MOUNT" -force -quiet 2>/dev/null \
            || true
    fi
    [[ -n "$STAGING" ]] && rm -rf "$STAGING"
    [[ -n "$WORK" ]] && rm -rf "$WORK"
    [[ -n "$KEXT_TEMP" ]] && rm -rf "$KEXT_TEMP"
    [[ -n "$GPU_TEMP" ]] && rm -rf "$GPU_TEMP"
}
trap cleanup EXIT

if [[ ! -d "$APP" ]]; then
    echo "✗ $APP not found — run ./build.sh first" >&2
    exit 1
fi
xattr -cr "$APP"
codesign --verify --deep --strict "$APP"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
OUT="dist/RyzenStatus-$VERSION.dmg"

echo "▸ Rendering installer background…"
swift Tools/MakeDMGBackground.swift build/dmg-background.png

echo "▸ Staging DMG contents…"
STAGING="$(mktemp -d)"
ditto "$APP" "$STAGING/$APP_NAME.app"
xattr -cr "$STAGING/$APP_NAME.app"
codesign --verify --deep --strict "$STAGING/$APP_NAME.app"
ln -s /Applications "$STAGING/Applications"
# Include our kexts for EFI/OC/Kexts/
# Only use a local kext build directory when ALLOW_LOCAL_KEXTS=1 is explicitly
# set; otherwise always prefer the pinned ReleaseAssets archive so a leftover
# gitignored build/dmg-kexts/ folder on a maintainer machine cannot silently
# bypass KEXT_PIN_* verification during a release build.
KEXT_DRIVER="SMCAMDProcessor_Source/build/dmg-kexts/AMDRyzenCPUPowerManagement.kext"
KEXT_PLUGIN="SMCAMDProcessor_Source/build/dmg-kexts/SMCAMDProcessor.kext"
KEXT_SOURCE_LOCAL=""
if [[ "${ALLOW_LOCAL_KEXTS:-0}" == "1" && -d "$KEXT_DRIVER" && -d "$KEXT_PLUGIN" ]]; then
    KEXT_SOURCE_LOCAL="1"
else
    KEXT_DRIVER=""
    KEXT_PLUGIN=""
fi
# Pin what SHIPS, not the container it arrived in.
#
# This replaced an EXPECTED_SHA on the zip archive. That pin had two problems.
# It verified the container: a legitimate rebuild from byte-identical binaries
# produced a different archive hash (proven — `ditto -c -k` is deterministic, but
# the archive embeds each entry's mtime, so fresh build timestamps alone change
# it), which trained whoever hit it to paste the new hash in and moved the gate
# toward decoration. And it only ran on the zip path, so the local-build path it
# could not see was the one that actually shipped.
#
# These four hashes are the two Mach-O binaries and the two Info.plists — the
# bytes the kernel loads and the identity it loads them under. They survive any
# repackaging and they cover BOTH provenance paths, because the check now runs on
# the staged bundles rather than on the archive.
# The source each pinned zip was built from, as one hash over every file's path
# and content. The pins prove the zip holds the reviewed binaries; this proves
# those binaries are the current source. AMDCCDScheduler's fixes of 2026-11-27
# never reached a DMG because the zip and its pins kept matching each other
# after the source moved on. Refresh with the zip, in the same commit.
kext_source_fingerprint() {
    find "$@" -type f ! -name .DS_Store -print0 | LC_ALL=C sort -z \
        | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}'
}
KEXT_PAIR_SOURCES=(SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement SMCAMDProcessor_Source/SMCAMDProcessor SMCAMDProcessor_Source/Config)
KEXT_PAIR_SOURCE_SHA="39e7ff38304135aa68c6cc3b86bdf32fd35c5247f194c2a2181fcb060841c25f"
KEXT_CCD_SOURCES=(SMCAMDProcessor_Source/AMDCCDScheduler/AMDCCDScheduler.cpp SMCAMDProcessor_Source/AMDCCDScheduler/Info.plist SMCAMDProcessor_Source/AMDCCDScheduler/build.sh)
KEXT_CCD_SOURCE_SHA="e4f5de2c32eb62a2a01c6ccdb41837ed5dd7dae4dea6ceea7da1f85331fde987"
KEXT_PIN_DRIVER_MACHO="3e9fb055e8f864a81c4077cddbfd32df28ce789ce2355d0c4c68420b0fba2c82"
KEXT_PIN_DRIVER_PLIST="b38f7e1486fe596cbcf119e2ee2e158d8289957266bd409d0fbd2147d0e42442"
KEXT_PIN_PLUGIN_MACHO="7dfa61b7c09126c5dd098c94d2c5fa49999eb0e60afda733c0f7907a3ccfb4cf"
KEXT_PIN_PLUGIN_PLIST="cfb09238e0900501860481601616048bf13034a268396d8a59677e6f5010f779"
if [[ ! -d "$KEXT_DRIVER" || ! -d "$KEXT_PLUGIN" ]] && [[ -f "ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip" ]]; then
    # Structural pre-check: assert the archive's top level is exactly the two
    # kext bundles. Unlike a hash this never needs updating on a rebuild, and it
    # catches the driver-only bug — a zip refreshed with only the driver — here, with a
    # message that names the cause, instead of downstream as a missing path.
    ZIP_ROOTS="$(unzip -Z1 "ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip" \
        | awk -F/ 'NF>0 {print $1}' | sort -u)"
    EXPECTED_ROOTS="$(printf 'AMDRyzenCPUPowerManagement.kext\nSMCAMDProcessor.kext\n')"
    if [[ "$ZIP_ROOTS" != "$EXPECTED_ROOTS" ]]; then
        echo "✗ Error: ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip does not contain exactly the two expected kexts." >&2
        echo "  expected at archive root:" >&2
        printf '%s\n' "$EXPECTED_ROOTS" | sed 's/^/    /' >&2
        echo "  found:" >&2
        printf '%s\n' "$ZIP_ROOTS" | sed 's/^/    /' >&2
        exit 1
    fi
    KEXT_TEMP="$(mktemp -d)"
    ditto -x -k "ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip" "$KEXT_TEMP"
    KEXT_DRIVER="$KEXT_TEMP/AMDRyzenCPUPowerManagement.kext"
    KEXT_PLUGIN="$KEXT_TEMP/SMCAMDProcessor.kext"
    echo "  ✓ Prebuilt AMD kexts extracted from ReleaseAssets (2 bundles, as expected)"
fi
if [[ -d "$KEXT_DRIVER" && -d "$KEXT_PLUGIN" ]]; then
    mkdir -p "$STAGING/Kexts"
    ditto "$KEXT_DRIVER" "$STAGING/Kexts/AMDRyzenCPUPowerManagement.kext"
    ditto "$KEXT_PLUGIN" "$STAGING/Kexts/SMCAMDProcessor.kext"
    rm -rf "$KEXT_TEMP"
    KEXT_TEMP=""
    # Report provenance and version of what actually got packaged.
    #
    # The SHA-256 gate above only runs when SMCAMDProcessor_Source/build/dmg-kexts/
    # is absent. On a maintainer machine that directory usually exists and is
    # gitignored, so locally built kexts were packaged with no verification and no
    # output saying so — `git status` clean, versioned state at one version, DMG
    # shipping another. That local path is legitimate (it is how new kexts reach
    # the test machine for hardware validation); what was wrong is that it was
    # silent.
    # PlistBuddy writes "File Doesn't Exist, Will Create:" to STDOUT (not stderr),
    # so 2>/dev/null cannot suppress it — guard on the file instead, or a broken
    # bundle would report that notice as its version string.
    PACKAGED_KEXT_PLIST="$STAGING/Kexts/AMDRyzenCPUPowerManagement.kext/Contents/Info.plist"
    if [[ -f "$PACKAGED_KEXT_PLIST" ]]; then
        PACKAGED_KEXT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
            "$PACKAGED_KEXT_PLIST" 2>/dev/null || echo 'unknown')"
    else
        PACKAGED_KEXT_VERSION="unknown"
    fi
    echo "  ✓ AMDRyzenCPUPowerManagement.kext $PACKAGED_KEXT_VERSION added to DMG"
    # Verify the CONTENT of what was staged, on both provenance paths.
    #
    # Strict on the ReleaseAssets path: a mismatch there means the reviewed
    # binaries are not the ones about to ship, which must never be published.
    # Reporting-only on the local path: a locally built kext is EXPECTED to differ
    # (that is how a new revision reaches the test machine), so the hashes are
    # printed to be recorded rather than compared. Printing them is the point —
    # it is what makes an unverified build identifiable after the fact.
    KEXT_CONTENT_OK="1"
    check_pin() {  # $1 label, $2 path, $3 expected sha
        local actual
        actual="$(shasum -a 256 "$2" | awk '{print $1}')"
        if [[ "$actual" == "$3" ]]; then
            return 0
        fi
        KEXT_CONTENT_OK=""
        echo "    $1: $actual" >&2
        return 1
    }
    check_pin "driver Mach-O" "$STAGING/Kexts/AMDRyzenCPUPowerManagement.kext/Contents/MacOS/AMDRyzenCPUPowerManagement" "$KEXT_PIN_DRIVER_MACHO" || true
    check_pin "driver Info.plist" "$STAGING/Kexts/AMDRyzenCPUPowerManagement.kext/Contents/Info.plist" "$KEXT_PIN_DRIVER_PLIST" || true
    check_pin "plugin Mach-O" "$STAGING/Kexts/SMCAMDProcessor.kext/Contents/MacOS/SMCAMDProcessor" "$KEXT_PIN_PLUGIN_MACHO" || true
    check_pin "plugin Info.plist" "$STAGING/Kexts/SMCAMDProcessor.kext/Contents/Info.plist" "$KEXT_PIN_PLUGIN_PLIST" || true
    for signed in AMDRyzenCPUPowerManagement SMCAMDProcessor; do
        if ! codesign --verify --deep --strict "$STAGING/Kexts/$signed.kext" 2>/dev/null; then
            KEXT_CONTENT_OK=""
            echo "    $signed.kext: code signature does not verify" >&2
        fi
    done
    # Strict on both paths: the staged pair must be the version the source says.
    #
    # The content pins above prove the zip holds the binaries that were reviewed,
    # not that those binaries are current. Kexts 3.43.0 and 3.44.0 went into
    # Version.xcconfig and the changelog while the zip still held 3.42.0 (and the
    # pins still matched it), so 1.94.4 to 1.95.3 shipped 3.42.0 with notes
    # promising 3.44.0. Comparing both version keys of both bundles to
    # Version.xcconfig, and to the version Hardware Validation expects, catches a
    # bump that forgot the zip, and a zip that forgot the bump.
    XCCONFIG="SMCAMDProcessor_Source/Config/Version.xcconfig"
    SOURCE_KEXT_VERSION="$(awk -F= '/^[[:space:]]*MARKETING_VERSION[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2}' "$XCCONFIG")"
    SOURCE_KEXT_BUILD="$(awk -F= '/^[[:space:]]*CURRENT_PROJECT_VERSION[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2}' "$XCCONFIG")"
    APP_EXPECTED_KEXT_VERSION="$(sed -nE 's/.*static let expectedKextVersion = "([^"]+)".*/\1/p' \
        Sources/RyzenStatus/Services/AMD/HardwareValidation.swift)"
    KEXT_VERSION_OK="1"
    if [[ -z "$SOURCE_KEXT_VERSION" || -z "$SOURCE_KEXT_BUILD" ]]; then
        echo "    could not read MARKETING_VERSION / CURRENT_PROJECT_VERSION from $XCCONFIG" >&2
        KEXT_VERSION_OK=""
    fi
    if [[ "$APP_EXPECTED_KEXT_VERSION" != "$SOURCE_KEXT_VERSION" ]]; then
        echo "    HardwareValidation.expectedKextVersion is '$APP_EXPECTED_KEXT_VERSION', $XCCONFIG says '$SOURCE_KEXT_VERSION'" >&2
        KEXT_VERSION_OK=""
    fi
    for staged in AMDRyzenCPUPowerManagement SMCAMDProcessor; do
        staged_plist="$STAGING/Kexts/$staged.kext/Contents/Info.plist"
        staged_short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$staged_plist" 2>/dev/null || true)"
        staged_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$staged_plist" 2>/dev/null || true)"
        if [[ "$staged_short" != "$SOURCE_KEXT_VERSION" || "$staged_build" != "$SOURCE_KEXT_BUILD" ]]; then
            echo "    $staged.kext is $staged_short ($staged_build), $XCCONFIG says $SOURCE_KEXT_VERSION ($SOURCE_KEXT_BUILD)" >&2
            KEXT_VERSION_OK=""
        fi
        # The driver compares these two and keeps SMCAMDProcessor off when they
        # differ. In 3.50.0 to 3.52.0 it compared another value and never let it in.
        staged_pair="$(/usr/libexec/PlistBuddy -c "Print :IOKitPersonalities:wtf.spinach.${staged}:AMDRyzenDriverVersion" "$staged_plist" 2>/dev/null || true)"
        if [[ "$staged_pair" != "$SOURCE_KEXT_VERSION" ]]; then
            echo "    $staged.kext names driver version '$staged_pair', $XCCONFIG says $SOURCE_KEXT_VERSION: SMCAMDProcessor would stay off" >&2
            KEXT_VERSION_OK=""
        fi
    done
    if [[ -z "$KEXT_SOURCE_LOCAL" ]]; then
        PAIR_SOURCE_NOW="$(kext_source_fingerprint "${KEXT_PAIR_SOURCES[@]}")"
        if [[ "$PAIR_SOURCE_NOW" != "$KEXT_PAIR_SOURCE_SHA" ]]; then
            echo "    the kext source changed since the zip was built (source $PAIR_SOURCE_NOW, zip built from $KEXT_PAIR_SOURCE_SHA)" >&2
            KEXT_VERSION_OK=""
        fi
    fi
    if [[ -z "$KEXT_VERSION_OK" ]]; then
        echo "✗ Error: the kexts about to ship are not the version, or not the build, of the current source." >&2
        echo "  Rebuild both kexts from this tree, bump Version.xcconfig if the code" >&2
        echo "  changed, and refresh ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip," >&2
        echo "  the four KEXT_PIN_* values and KEXT_PAIR_SOURCE_SHA in the same commit." >&2
        exit 1
    fi
    echo "  ✓ Both kexts are $SOURCE_KEXT_VERSION, as $XCCONFIG declares, built from the current source"
    # Strict on both paths: floating point in a rendezvous handler corrupts
    # the registers of whatever program that CPU interrupted, whoever built it.
    if ! python3 -B Tools/check-kext-fpu.py "$STAGING/Kexts/AMDRyzenCPUPowerManagement.kext/Contents/MacOS/AMDRyzenCPUPowerManagement" >&2; then
        echo "✗ Error: the driver uses the FPU in interrupt context (Tools/check-kext-fpu.py)." >&2
        exit 1
    fi
    if [[ -n "$KEXT_SOURCE_LOCAL" ]]; then
        echo "  ⚠ Source: LOCAL BUILD (SMCAMDProcessor_Source/build/dmg-kexts/) — content pins NOT enforced."
        echo "    These binaries are unverified. Do not publish this DMG until the"
        echo "    hardware probes pass on a real machine."
        if [[ -z "$KEXT_CONTENT_OK" ]]; then
            echo "    Content differs from the pinned release binaries (hashes above) — expected for a new kext revision."
        else
            echo "    Content matches the pinned release binaries."
        fi
    elif [[ -z "$KEXT_CONTENT_OK" ]]; then
        echo "✗ Error: staged kext content does not match the pinned release binaries." >&2
        echo "  The ReleaseAssets zip extracted successfully but its contents are not" >&2
        echo "  the reviewed ones. Refusing to build a DMG from unrecognised binaries." >&2
        echo "  If this is an intentional kext update, refresh the four KEXT_PIN_* values" >&2
        echo "  in Tools/make-dmg.sh in the same commit as the new zip." >&2
        exit 1
    else
        echo "    Source: ReleaseAssets zip, content pins + code signature verified."
    fi
    echo "  ✓ SMCAMDProcessor.kext added to DMG"
    # Assert what actually landed, instead of trusting the echoes above.
    #
    # The two `ditto` calls are covered by `set -e`, but nothing verified that the
    # staged bundles are intact — and every packaging bug found so far took the
    # shape of a success message that was not tied to the work it described.
    for staged in AMDRyzenCPUPowerManagement SMCAMDProcessor; do
        if [[ ! -f "$STAGING/Kexts/$staged.kext/Contents/Info.plist" ]]; then
            echo "✗ Error: $staged.kext was reported as added but is not present in the staged DMG" >&2
            exit 1
        fi
    done
else
    # A DMG with no kexts is a BROKEN artifact, not a warning.
    #
    # This branch used to `echo … >&2` and continue, so the script exited 0 and CI
    # stayed green while publishing a DMG whose Kexts/ folder did not exist. That
    # is exactly what happened between kext 3.34.13 and 3.34.14: the pinned zip had
    # been refreshed with only AMDRyzenCPUPowerManagement.kext, so the extracted
    # $KEXT_PLUGIN path never existed, this branch was taken on every clean clone,
    # and the release workflow would have shipped the first kext-less DMG.
    #
    # Failing loudly here is the mechanism fix; refreshing the zip was only the
    # symptom fix. Set ALLOW_NO_KEXTS=1 for the rare deliberate app-only image.
    if [[ -n "${ALLOW_NO_KEXTS:-}" ]]; then
        echo "  ⚠ No kexts staged — continuing because ALLOW_NO_KEXTS is set." >&2
        echo "    This DMG installs the app only; users must supply their own kexts." >&2
    else
        echo "✗ Error: no kexts available, so the DMG would ship without them." >&2
        echo "  Checked, and at least one is missing:" >&2
        echo "    local driver : SMCAMDProcessor_Source/build/dmg-kexts/AMDRyzenCPUPowerManagement.kext" >&2
        echo "    local plugin : SMCAMDProcessor_Source/build/dmg-kexts/SMCAMDProcessor.kext" >&2
        echo "    zip fallback : ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip" >&2
        echo "  Most likely cause: the zip is present but does not contain BOTH kexts" >&2
        echo "  at its archive root. Verify with:" >&2
        echo "    unzip -l ReleaseAssets/AMDRyzenCPUPowerManagement-Kexts.zip | grep '\.kext/$'" >&2
        echo "  To build an app-only image on purpose: ALLOW_NO_KEXTS=1 ./Tools/make-dmg.sh" >&2
        exit 1
    fi
fi
# AMDCCDScheduler.kext: the experimental third kext (docs/CCD_SCHEDULER.md). It ships
# next to the pair above but is checked on its own, with the same two provenance
# paths: a local build only with ALLOW_LOCAL_KEXTS=1 (hashes printed, not enforced),
# otherwise ReleaseAssets/AMDCCDScheduler-Kext.zip with its content pinned. A DMG
# that has the pair but lost this kext is refused, unless ALLOW_NO_CCD_KEXT=1.
KEXT_CCD_LOCAL="SMCAMDProcessor_Source/build/AMDCCDScheduler/AMDCCDScheduler.kext"
KEXT_CCD_ZIP="ReleaseAssets/AMDCCDScheduler-Kext.zip"
KEXT_PIN_CCD_MACHO="a7a4108a769858dd25efc463bed8604a6542d0c578726d043dbde920d9d80788"
KEXT_PIN_CCD_PLIST="1dc3d05e066e70060609df5a14ebddf2c14890156aef02705bec85342831cd6e"
if [[ -d "$STAGING/Kexts" ]]; then
    CCD_SOURCE=""
    if [[ "${ALLOW_LOCAL_KEXTS:-0}" == "1" && -d "$KEXT_CCD_LOCAL" ]]; then
        ditto "$KEXT_CCD_LOCAL" "$STAGING/Kexts/AMDCCDScheduler.kext"
        CCD_SOURCE="local"
    elif [[ -f "$KEXT_CCD_ZIP" ]]; then
        CCD_ROOTS="$(zipinfo -1 "$KEXT_CCD_ZIP" | awk -F/ '{print $1}' | sort -u)"
        if [[ "$CCD_ROOTS" != "AMDCCDScheduler.kext" ]]; then
            echo "✗ Error: $KEXT_CCD_ZIP must contain exactly AMDCCDScheduler.kext at its root." >&2
            exit 1
        fi
        ditto -x -k "$KEXT_CCD_ZIP" "$STAGING/Kexts"
        CCD_SOURCE="zip"
    fi
    if [[ -n "$CCD_SOURCE" ]]; then
        CCD_K="$STAGING/Kexts/AMDCCDScheduler.kext"
        if [[ ! -f "$CCD_K/Contents/Info.plist" || ! -f "$CCD_K/Contents/MacOS/AMDCCDScheduler" ]]; then
            echo "✗ Error: AMDCCDScheduler.kext is incomplete in the staged DMG." >&2
            exit 1
        fi
        CCD_OK="1"
        CCD_MACHO_SHA="$(shasum -a 256 "$CCD_K/Contents/MacOS/AMDCCDScheduler" | awk '{print $1}')"
        CCD_PLIST_SHA="$(shasum -a 256 "$CCD_K/Contents/Info.plist" | awk '{print $1}')"
        [[ "$CCD_MACHO_SHA" == "$KEXT_PIN_CCD_MACHO" ]] || { CCD_OK=""; echo "    ccd Mach-O: $CCD_MACHO_SHA" >&2; }
        [[ "$CCD_PLIST_SHA" == "$KEXT_PIN_CCD_PLIST" ]] || { CCD_OK=""; echo "    ccd Info.plist: $CCD_PLIST_SHA" >&2; }
        if ! codesign --verify --deep --strict "$CCD_K" 2>/dev/null; then
            CCD_OK=""
            echo "    AMDCCDScheduler.kext: code signature does not verify" >&2
        fi
        CCD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CCD_K/Contents/Info.plist" 2>/dev/null || echo unknown)"
        CCD_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$CCD_K/Contents/Info.plist" 2>/dev/null || echo unknown)"
        CCD_SRC_PLIST="SMCAMDProcessor_Source/AMDCCDScheduler/Info.plist"
        CCD_SRC_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CCD_SRC_PLIST" 2>/dev/null || true)"
        CCD_SRC_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$CCD_SRC_PLIST" 2>/dev/null || true)"
        if [[ "$CCD_VERSION" != "$CCD_SRC_VERSION" || "$CCD_BUILD" != "$CCD_SRC_BUILD" ]]; then
            echo "✗ Error: AMDCCDScheduler.kext is $CCD_VERSION ($CCD_BUILD), $CCD_SRC_PLIST says $CCD_SRC_VERSION ($CCD_SRC_BUILD)." >&2
            exit 1
        fi
        if [[ "$CCD_SOURCE" == "zip" ]]; then
            CCD_SOURCE_NOW="$(kext_source_fingerprint "${KEXT_CCD_SOURCES[@]}")"
            if [[ "$CCD_SOURCE_NOW" != "$KEXT_CCD_SOURCE_SHA" ]]; then
                echo "✗ Error: AMDCCDScheduler's source changed since $KEXT_CCD_ZIP was built." >&2
                echo "    source $CCD_SOURCE_NOW, zip built from $KEXT_CCD_SOURCE_SHA" >&2
                echo "  Rebuild it with SMCAMDProcessor_Source/AMDCCDScheduler/build.sh, bump its" >&2
                echo "  Info.plist version, and refresh the zip, KEXT_PIN_CCD_* and" >&2
                echo "  KEXT_CCD_SOURCE_SHA in the same commit." >&2
                exit 1
            fi
        fi
        if [[ "$CCD_SOURCE" == "local" ]]; then
            echo "  ⚠ AMDCCDScheduler.kext $CCD_VERSION from a LOCAL BUILD — content pins NOT enforced."
        elif [[ -z "$CCD_OK" ]]; then
            echo "✗ Error: AMDCCDScheduler.kext in $KEXT_CCD_ZIP does not match its pins." >&2
            echo "  For an intentional update, refresh KEXT_PIN_CCD_* in the same commit as the zip." >&2
            exit 1
        else
            echo "  ✓ AMDCCDScheduler.kext $CCD_VERSION added to DMG (zip, pins + code signature verified)"
        fi
    elif [[ -n "${ALLOW_NO_CCD_KEXT:-}" ]]; then
        echo "  ⚠ AMDCCDScheduler.kext not staged — continuing because ALLOW_NO_CCD_KEXT is set." >&2
    else
        echo "✗ Error: AMDCCDScheduler.kext is missing ($KEXT_CCD_ZIP not found)." >&2
        echo "  Build it with SMCAMDProcessor_Source/AMDCCDScheduler/build.sh and pack it there," >&2
        echo "  or set ALLOW_NO_CCD_KEXT=1 for an image without it." >&2
        exit 1
    fi
fi
# The GPU parts (AMD Radeon RX 6000): the "RyzenStatus GPU" installer, built here
# (pure Swift, so CI can), with the parts from ReleaseAssets/GPU-Package.zip inside
# it in Contents/Resources/GPU, where the app looks first. The parts are built only
# by Tools/build-gpu-assets.sh on a Mac with Lilu; this script checks them against
# the pinned SHA256SUMS and compiles none of them.
echo "▸ GPU parts…"
GPU_PAYLOAD_SUMS_SHA256="$GPU_PAYLOAD_SUMS_SHA256" zsh GPU/installer/build.sh > /dev/null
codesign --verify --deep --strict "$GPU_APP_BUILD"
if [[ ! -f "$GPU_ZIP" ]]; then
    echo "✗ Error: $GPU_ZIP is missing; build it with Tools/build-gpu-assets.sh." >&2
    exit 1
fi
GPU_ZIP_ROOTS="$(zipinfo -1 "$GPU_ZIP" | awk -F/ 'NF>0 {print $1}' | sort -u)"
if [[ "$GPU_ZIP_ROOTS" != "GPU" ]]; then
    echo "✗ Error: $GPU_ZIP must hold exactly one folder, GPU/, at its top; found:" >&2
    printf '%s\n' "$GPU_ZIP_ROOTS" | sed 's/^/    /' >&2
    exit 1
fi
GPU_TEMP="$(mktemp -d)"
ditto -x -k "$GPU_ZIP" "$GPU_TEMP"
GPU_PARTS="$GPU_TEMP/GPU"
GPU_SUMS_ACTUAL="$(shasum -a 256 "$GPU_PARTS/SHA256SUMS" | awk '{print $1}')"
if [[ "$GPU_SUMS_ACTUAL" != "$GPU_PAYLOAD_SUMS_SHA256" ]]; then
    echo "✗ Error: the SHA256SUMS in $GPU_ZIP is not the pinned one." >&2
    echo "    pinned: $GPU_PAYLOAD_SUMS_SHA256" >&2
    echo "    found : $GPU_SUMS_ACTUAL" >&2
    echo "  These are not the reviewed GPU parts. For an intentional update, run" >&2
    echo "  Tools/build-gpu-assets.sh and commit the zip with the GPU_PAYLOAD_SUMS_SHA256 it prints." >&2
    exit 1
fi
if ! (cd "$GPU_PARTS" && shasum -a 256 -c -s SHA256SUMS); then
    echo "✗ Error: a file of the GPU parts does not match SHA256SUMS." >&2
    exit 1
fi
# shasum -c checks only what is listed: an extra file, or a link out of the
# folder, would ride along unchecked.
GPU_LISTED="$(cd "$GPU_PARTS" && awk '{ sub(/^[0-9a-f]+  /, ""); print }' SHA256SUMS | LC_ALL=C sort)"
GPU_PRESENT="$(cd "$GPU_PARTS" && find . -type f ! -path ./SHA256SUMS | LC_ALL=C sort)"
if [[ "$GPU_LISTED" != "$GPU_PRESENT" || -n "$(find "$GPU_PARTS" -type l)" ]]; then
    echo "✗ Error: the GPU parts hold files or links that SHA256SUMS does not list." >&2
    exit 1
fi
# The scripts and documents in the parts are copies of files in GPU/. Each one must
# still be the file in this tree: the pin above proves the zip is the reviewed one,
# not that it was rebuilt after GPU/ changed (1.95.3 carried GPU/README.md and
# GPU/docs/status.md from before the last GPU/ commit). Built files (build/,
# dist/) have no copy here and are covered by the pin and SHA256SUMS.
GPU_STALE=""
while IFS= read -r line; do
    gpu_sha="${line%%  *}"
    gpu_rel="${line#*  ./}"
    [[ "$gpu_rel" == */build/* || "$gpu_rel" == */dist/* ]] && continue
    [[ -f "GPU/$gpu_rel" ]] || continue
    if [[ "$(shasum -a 256 "GPU/$gpu_rel" | awk '{print $1}')" != "$gpu_sha" ]]; then
        echo "    GPU/$gpu_rel differs from its copy in $GPU_ZIP" >&2
        GPU_STALE="1"
    fi
done < "$GPU_PARTS/SHA256SUMS"
if [[ -n "$GPU_STALE" ]]; then
    echo "✗ Error: $GPU_ZIP was built before the GPU/ files above changed." >&2
    echo "  Rebuild it with Tools/build-gpu-assets.sh (VCNVT_JPEG_DECODER=1 VCNVT_LEGACY_DECODERS=1," >&2
    echo "  SOURCE_DATE_EPOCH of the shipped build when only documents changed) and commit the" >&2
    echo "  zip with the GPU_PAYLOAD_SUMS_SHA256 it prints." >&2
    exit 1
fi
# Every plug-in and kext the installer offers must be in the parts. A package
# built without the JPEG, MPEG-2, VC-1 and MPEG-4 decoders is consistent with its
# own SHA256SUMS and its pin, so nothing above notices what it lacks.
GPU_ENC="encode/dist/VCNEncodeFix-$(cat "$GPU_PARTS/encode/VERSION")"
GPU_MUST_SHIP=(
    decode/build/AV1VCNDecoder.bundle
    decode/build/VP9VCNDecoder.bundle
    decode/build/MPEG2VCNDecoder.bundle
    decode/build/VC1VCNDecoder.bundle
    decode/build/MPEG4VCNDecoder.bundle
    decode/build/JPEGVCNDecoder.bundle
    decode/build/VCNVTLoader.kext
    sensors/build/GPUSensors.kext
    jpeg/build/VCNJpeg.kext
    "$GPU_ENC/Kexts/VCNEncodeFloor.kext"
)
GPU_MISSING=""
for gpu_part in "${GPU_MUST_SHIP[@]}"; do
    gpu_name="${gpu_part##*/}"
    if [[ ! -f "$GPU_PARTS/$gpu_part/Contents/MacOS/${gpu_name%.*}" ]] \
        || ! codesign --verify --strict "$GPU_PARTS/$gpu_part" 2>/dev/null; then
        echo "    $gpu_part is missing or its signature does not verify" >&2
        GPU_MISSING="1"
    fi
done
if [[ -n "$GPU_MISSING" ]]; then
    echo "✗ Error: $GPU_ZIP lacks parts that must ship." >&2
    echo "  Rebuild it with Tools/build-gpu-assets.sh and commit the zip with the" >&2
    echo "  GPU_PAYLOAD_SUMS_SHA256 it prints." >&2
    exit 1
fi
mkdir "$STAGING/$GPU_FOLDER"
GPU_APP="$STAGING/$GPU_FOLDER/$GPU_APP_NAME.app"
ditto "$GPU_APP_BUILD" "$GPU_APP"
ditto "$GPU_PARTS" "$GPU_APP/Contents/Resources/GPU"
xattr -cr "$GPU_APP"
# Sign again: the parts are now resources of the app, and its seal must cover them.
# codesign's own words are kept for the log when it fails ("replacing existing
# signature" is all it says when it works).
if ! GPU_SIGN_OUT="$(codesign -f -s - "$GPU_APP" 2>&1)"; then
    echo "✗ Error: $GPU_APP_NAME.app could not be signed again:" >&2
    printf '%s\n' "$GPU_SIGN_OUT" | sed 's/^/    /' >&2
    exit 1
fi
codesign --verify --deep --strict "$GPU_APP"
# The app itself says where it finds its parts (no window opens).
GPU_FOUND="$("$GPU_APP/Contents/MacOS/RyzenStatusGPUInstaller" --print-payload)" || {
    echo "✗ Error: $GPU_APP_NAME does not find its parts: $GPU_FOUND" >&2
    exit 1
}
if [[ "$GPU_FOUND" != "bundled: "*"/$GPU_FOLDER/$GPU_APP_NAME.app/Contents/Resources/GPU" ]]; then
    echo "✗ Error: $GPU_APP_NAME found its parts somewhere else: $GPU_FOUND" >&2
    exit 1
fi
GPU_INFO="$(head -n 1 "$GPU_PARTS/BUILD-INFO.txt")"
echo "  ✓ $GPU_FOLDER/$GPU_APP_NAME.app, parts verified against the pinned SHA256SUMS (${GPU_INFO%%:*})"
# The three GPU kexts also go to Kexts/, for those who put kexts on their EFI by
# hand, with the license and notices that must travel with them (Lilu's BSD
# 3-Clause, compiled into all three, is in NOTICE.md). Copied from the verified parts.
mkdir -p "$STAGING/Kexts"
for gpu_kext in sensors/build/GPUSensors.kext decode/build/VCNVTLoader.kext "$GPU_ENC/Kexts/VCNEncodeFloor.kext"; do
    ditto "$GPU_PARTS/$gpu_kext" "$STAGING/Kexts/${gpu_kext:t}"
    codesign --verify --deep --strict "$STAGING/Kexts/${gpu_kext:t}"
done
cp "$GPU_PARTS/LICENSE" "$STAGING/Kexts/GPU-LICENSE.txt"
cp "$GPU_PARTS/NOTICE.md" "$STAGING/Kexts/GPU-NOTICE.md"
echo "  ✓ GPUSensors.kext, VCNVTLoader.kext and VCNEncodeFloor.kext added to Kexts/, with GPU-LICENSE.txt and GPU-NOTICE.md"
cp Tools/dmg-README.txt "$STAGING/README.txt"
mkdir "$STAGING/.background"
cp build/dmg-background.png "$STAGING/.background/background.png"
# Seed the window layout from a checked-in .DS_Store.
#
# The Finder automation below is the only thing that positions the icons and
# applies the background, and it needs Automation (Apple Events) permission for
# Finder. A GitHub runner has no Finder session at all, and a local shell that
# was never granted the permission gets `-10004 privilege violation`, so BOTH
# produce an unstyled DMG while still exiting 0 — the branding silently
# disappeared with no failure anywhere.
#
# Seeding the layout here makes styling the default rather than a side effect of
# a permission: hdiutil bakes this .DS_Store into the image, and the AppleScript
# then either succeeds and refines it or fails harmlessly on top of a volume that
# already looks right. The alias inside resolves because the volume name is
# always "$VOLUME" and the background always sits at .background/background.png.
if [[ -f "Tools/dmg-layout.DS_Store" ]]; then
    cp "Tools/dmg-layout.DS_Store" "$STAGING/.DS_Store"
    echo "  ✓ Window layout seeded from Tools/dmg-layout.DS_Store"
else
    echo "  ⚠ Tools/dmg-layout.DS_Store missing — styling depends on Finder automation" >&2
fi

echo "▸ Creating writable image…"
WORK="$(mktemp -d)"
RW="$WORK/rw.dmg"
# Clear any stale mount left by a previous attempt on the same runner: only a
# disk image's, found by device in hdiutil info, so a volume of that name that
# hdiutil did not mount is left alone. The mount is matched as a whole field of
# the line (it can sit in the dev node's line or on one of its own), so a
# longer path that merely starts with it does not count.
stale_dev=$(hdiutil info 2>/dev/null | awk -v vol="/Volumes/$VOLUME" '
    $1 ~ /^\/dev\/disk/ { dev=$1 }
    { for (i = 1; i <= NF; i++) if ($i == vol) { print dev; exit } }') || true
[[ -n "$stale_dev" ]] && hdiutil detach "$stale_dev" -force 2>/dev/null || true
# hdiutil can fail transiently on CI runners; retry a few times. No -quiet, so a
# real error is visible in the build log rather than swallowed.
created=0
for attempt in 1 2 3; do
    if hdiutil create -volname "$VOLUME" -srcfolder "$STAGING" -fs HFS+ -format UDRW -ov "$RW"; then
        created=1
        break
    fi
    echo "  hdiutil create failed (attempt $attempt of 3), retrying…" >&2
    rm -f "$RW"
    sleep 3
done
if [[ $created -ne 1 ]]; then
    echo "✗ Could not create the disk image after 3 attempts" >&2
    exit 1
fi
ATTACH_OUTPUT="$(hdiutil attach "$RW" -nobrowse)"
MOUNT="$(printf '%s\n' "$ATTACH_OUTPUT" | awk '/\/Volumes\// {print substr($0, index($0, "/Volumes/")); exit}')"
MOUNT_DEV="$(printf '%s\n' "$ATTACH_OUTPUT" | awk '/^\/dev\/disk/ {print $1; exit}')"
if [[ -z "$MOUNT" || ! -d "$MOUNT" ]]; then
    echo "✗ Could not find mounted volume in hdiutil output" >&2
    printf '%s\n' "$ATTACH_OUTPUT" >&2
    exit 1
fi

# Detach the image by its device, not its mount point: Finder can let go of the
# volume late (a single detach failed), or the volume can already be gone from
# /Volumes when the detach runs ("No such file or directory"), and with -quiet
# under set -e either one stopped the script with exit 1 and no message (CI,
# Dec 2026). Retry, then force; an image that is no longer attached is done.
image_attached() { hdiutil info 2>/dev/null | grep -q "^$1[[:space:]]"; }
detach_mount() {
    local dev="$1" try
    for try in 1 2 3 4 5; do
        hdiutil detach "$dev" -quiet 2>/dev/null && return 0
        image_attached "$dev" || return 0
        sleep 2
    done
    hdiutil detach "$dev" -force && return 0
    image_attached "$dev" || return 0
    echo "✗ Error: could not detach $dev" >&2
    return 1
}

echo "▸ Arranging window (icons, arrow, background)…"
# Finder automation lays out the window; best-effort so a headless hiccup never
# fails the release (the DMG is still valid, just unstyled that once).
# The same window size and positions as Tools/dmg-layout.DS_Store (regenerate it
# with Tools/dmg-layout.py after changing them) and the arrow of
# Tools/MakeDMGBackground.swift. The GPU folder goes last: a wrong item name stops
# the rest of the tell block, so it can only cost its own position.
KEXT_POSITION=""
if [[ -d "$STAGING/Kexts" ]]; then
    KEXT_POSITION='set position of item "Kexts" of container window to {150, 120}'
fi
osascript <<APPLESCRIPT &
tell application "Finder"
    tell disk "$VOLUME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 800, 680}
        set theOptions to the icon view options of container window
        set arrangement of theOptions to not arranged
        set icon size of theOptions to 128
        set text size of theOptions to 13
        set background picture of theOptions to file ".background:background.png"
$KEXT_POSITION
        set position of item "$APP_NAME.app" of container window to {150, 275}
        set position of item "Applications" of container window to {450, 275}
        set position of item "README.txt" of container window to {300, 400}
        set position of item "$GPU_FOLDER" of container window to {450, 120}

        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT
STYLE_PID=$!
STYLE_STATUS=0
STYLE_TIMED_OUT=0
for _ in {1..25}; do
    if ! kill -0 "$STYLE_PID" 2>/dev/null; then
        wait "$STYLE_PID" || STYLE_STATUS=$?
        break
    fi
    sleep 1
done
if kill -0 "$STYLE_PID" 2>/dev/null; then
    STYLE_TIMED_OUT=1
    kill "$STYLE_PID" 2>/dev/null || true
    sleep 1
    kill -9 "$STYLE_PID" 2>/dev/null || true
    wait "$STYLE_PID" 2>/dev/null || true
fi
if (( STYLE_TIMED_OUT )); then
    echo "  (window styling timed out; continuing with a valid unstyled DMG)"
elif (( STYLE_STATUS != 0 )); then
    echo "  (window styling skipped)"
fi

sync
detach_mount "$MOUNT_DEV"
MOUNT=""

echo "▸ Compressing…"
mkdir -p dist
rm -f "$OUT"
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$OUT" -quiet

# Check the image people download, mounted read-only, not the staging folder.
echo "▸ Checking the finished image…"
ATTACH_OUTPUT="$(hdiutil attach "$OUT" -readonly -nobrowse -noautoopen)"
MOUNT="$(printf '%s\n' "$ATTACH_OUTPUT" | awk '/\/Volumes\// {print substr($0, index($0, "/Volumes/")); exit}')"
MOUNT_DEV="$(printf '%s\n' "$ATTACH_OUTPUT" | awk '/^\/dev\/disk/ {print $1; exit}')"
image_fail() {
    echo "✗ Error: $1" >&2
    rm -f "$OUT"
    exit 1
}
[[ -n "$MOUNT" && -d "$MOUNT" ]] || image_fail "could not mount $OUT to check it"
for item in "$APP_NAME.app" Applications Kexts README.txt "$GPU_FOLDER"; do
    [[ -e "$MOUNT/$item" ]] || image_fail "$item is missing from the DMG"
done
# The rule the old updaters need: one .app at the top, and it is RyzenStatus.app.
ROOT_APPS="$(cd "$MOUNT" && find . -maxdepth 1 -name '*.app' | sort | tr '\n' ' ')"
[[ "$ROOT_APPS" == "./$APP_NAME.app " ]] \
    || image_fail "the top of the DMG must hold only $APP_NAME.app; it holds: $ROOT_APPS"
MOUNTED_GPU_APP="$MOUNT/$GPU_FOLDER/$GPU_APP_NAME.app"
GPU_VERIFY_OUT="$(codesign --verify --deep --strict "$MOUNTED_GPU_APP" 2>&1)" \
    || image_fail "$GPU_FOLDER/$GPU_APP_NAME.app does not verify in the DMG: ${GPU_VERIFY_OUT//$'\n'/; }"
[[ "$("$MOUNTED_GPU_APP/Contents/MacOS/RyzenStatusGPUInstaller" --print-payload)" \
        == "bundled: $MOUNTED_GPU_APP/Contents/Resources/GPU" ]] \
    || image_fail "$GPU_APP_NAME does not find its parts inside itself in the DMG"
(cd "$MOUNTED_GPU_APP/Contents/Resources/GPU" && shasum -a 256 -c -s SHA256SUMS) \
    || image_fail "the GPU parts in the DMG do not match SHA256SUMS"
for item in GPUSensors.kext VCNVTLoader.kext VCNEncodeFloor.kext GPU-LICENSE.txt GPU-NOTICE.md; do
    [[ -e "$MOUNT/Kexts/$item" ]] || image_fail "Kexts/$item is missing from the DMG"
done
detach_mount "$MOUNT_DEV"
MOUNT=""
echo "  ✓ one app at the top, $GPU_FOLDER/$GPU_APP_NAME.app finds its parts, Kexts/ complete"

echo "✓ DMG ready: $OUT ($(stat -f %z "$OUT") bytes)"
