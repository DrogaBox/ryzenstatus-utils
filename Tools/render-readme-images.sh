#!/bin/zsh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 RyzenStatus

# Renders the README screenshots (docs/assets/readme) from the app's own
# SwiftUI views, in English and dark mode, with sample data.
#
# Nothing is captured from the screen and the app is never launched: the views
# are compiled into a small renderer (Tools/readme-render) and drawn into
# windows placed far outside every display. The renderer runs in a sandbox
# (Tools/readme-render/sandbox.sb) that refuses the kext, GPU and SMC
# connections and the network, and lets it write only to its work folder and
# the output folder. Its preferences live in a throwaway home folder.
#
# Usage: ./Tools/render-readme-images.sh [output-dir]
#   output-dir defaults to docs/assets/readme. Run it again at every release.
#   READMERENDER_ONLY=settings-fans.png[,…]  renders just those images.
#   READMERENDER_DUMP=1                      lists glass and vibrancy layers.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

OUT="${1:-$ROOT/docs/assets/readme}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd -P)"

SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET="x86_64-apple-macosx14.0"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/readme-render.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

echo "▸ Preparing sources…"
mkdir -p "$WORK/src" "$WORK/home"
rsync -a --exclude 'main.swift' Sources/RyzenStatus/ "$WORK/src/"

# The renderer sets sample values on the app's models, many of which are
# read-only outside their own file. In this throwaway copy only, setters are
# widened to the module. Widening access never changes behaviour.
find "$WORK/src" -name '*.swift' -print0 \
    | xargs -0 perl -pi -e 's/\b(?:file)?private\(set\)\s+//g'

# The samplers would replace the sample data with this Mac's own readings
# (or with "no kext", since the sandbox refuses the connection). Each of these
# functions returns at once in the renderer's copy. A changed signature stops
# the script here instead of rendering live data.
HOLDS=(
    "Services/SystemMonitor/SystemMonitor.swift|private func refresh(suppressImmediateGPU: Bool = false, forcing: Set<MonitorSamplingKind> = []) {"
    "UI/Settings/AmdPowerControlsModel.swift|    func beginLiveSync() {"
    "UI/Settings/AmdPowerControlsModel.swift|    func syncFromKext() async {"
    "Services/AMD/FanCurveController.swift|    func refreshFansInitial() {"
    "Services/AMD/FanCurveController.swift|    private func updatePollTimer() {"
    # No fan write reaches a driver, and none can mark the driver missing.
    "Services/AMD/FanCurveController.swift|    private func enqueueKextWrite(_ job: @escaping @MainActor @Sendable (FanCurveController) async -> Void) {"
    # The island's own window must never come up on a display.
    "Services/Notch/NotchService.swift|    func syncWithPreferences() {"
)
for hold in "${HOLDS[@]}"; do
    file="$WORK/src/${hold%%|*}"
    anchor="${hold#*|}"
    if [[ ! -f "$file" || "$(grep -cF -- "$anchor" "$file")" != "1" ]]; then
        echo "✗ Not found once in ${hold%%|*}: $anchor" >&2
        echo "  Update HOLDS in $0." >&2
        exit 1
    fi
    ANCHOR="$anchor" perl -pi -e 'if (index($_, $ENV{ANCHOR}) >= 0) { $_ .= "        if ReadmeRender.holdsModels { return }\n" }' "$file"
done

echo "▸ Compiling the renderer…"
swiftc -Onone -j "$(sysctl -n hw.logicalcpu)" -suppress-warnings -target "$TARGET" -sdk "$SDK" \
    $(find "$WORK/src" -name '*.swift' | sort) \
    Tools/readme-render/*.swift \
    -module-cache-path "$WORK/module-cache" \
    -o "$WORK/readme-render"

# A small bundle around the renderer, so the views find the app's images and
# strings. Its own bundle id keeps it away from the app's preferences.
echo "▸ Assembling the renderer bundle…"
APP="$WORK/Readme Render.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$WORK/icons"
mv "$WORK/readme-render" "$APP/Contents/MacOS/readme-render"
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.ryzenstatus.readme-render" \
    -c "Set :CFBundleExecutable readme-render" \
    -c "Set :CFBundleName Readme Render" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :CFBundleDisplayName" "$APP/Contents/Info.plist" 2>/dev/null || true
cp CHANGELOG.md "$APP/Contents/Resources/"
for lproj in Resources/*.lproj(N); do cp -R "$lproj" "$APP/Contents/Resources/"; done
[[ -d Resources/Images ]] && cp -R Resources/Images "$APP/Contents/Resources/"
swift Tools/MakeIcon.swift "$WORK/icons/AppIcon.iconset" >/dev/null
cp "$WORK/icons/MenuBarIcon.png" "$WORK/icons/MenuBarIcon@2x.png" "$WORK/icons/BrandMark.png" \
    "$APP/Contents/Resources/"

echo "▸ Rendering…"
CFFIXED_USER_HOME="$WORK/home" HOME="$WORK/home" \
    sandbox-exec -f Tools/readme-render/sandbox.sb -D WORK="$WORK" -D OUT="$OUT" \
    "$APP/Contents/MacOS/readme-render" "$OUT" -AppleLanguages '(en-US)' -AppleLocale en_US

echo "✓ Images in $OUT"
