#!/bin/zsh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 RyzenStatus

# Cleanly removes RyzenStatus and every piece of system state it created:
# the login item, TCC permissions, preferences, saved state, caches and (if
# present) the password-free closed-lid sudoers rule and the service that allows
# GPU changes after a restart. Leaves no dead entries behind.
# Also clears the pre-rename "RyzenStatus Utils.app" if it is still around.
set -uo pipefail

BUNDLE="com.ryzenstatus.utils"
APP="/Applications/RyzenStatus.app"
LEGACY_APP="/Applications/RyzenStatus Utils.app"

echo "▸ Quitting…"
pkill -x RyzenStatus 2>/dev/null || true
pkill -x RyzenStatusUtils 2>/dev/null || true
sleep 0.5

# Detach from the system from inside whichever bundle still exists: unregisters
# the login item (no BTM tombstone) and restores normal sleep.
for candidate in "$APP/Contents/MacOS/RyzenStatus" "$LEGACY_APP/Contents/MacOS/RyzenStatusUtils"; do
    if [[ -x "$candidate" ]]; then
        echo "▸ Detaching login item and restoring sleep…"
        "$candidate" --uninstall || true
        break
    fi
done

# What the hidden macOS options were before RyzenStatus changed them. It goes
# away once they are all back, and the app is what puts them back.
OWED="$HOME/Library/Application Support/$BUNDLE/hidden-settings.plist"
if [[ -e "$OWED" ]]; then
    echo "✗ Some hidden macOS options could not be put back, so nothing was removed."
    echo "  Open RyzenStatus, use Put Everything Back in Hidden macOS settings and run this again."
    echo "  To remove it anyway and leave them as they are now, delete this file first:"
    echo "  $OWED"
    exit 1
fi

# What only an administrator can undo, asked for once: sleep, if the app left it
# off, the closed-lid rule, and the root service that allows GPU changes at every
# start-up. Without the app nothing puts these back, so it stays until they are.
RULES=(/etc/sudoers.d/ryzenstatus-clamshell /etc/sudoers.d/ryzenstatus-utils-clamshell)
GPU_ARM="$BUNDLE.gpu-arm"
GPU_ARM_PLIST="/Library/LaunchDaemons/$GPU_ARM.plist"
SLEEP_OFF=0
[[ "$(defaults read "$BUNDLE" ryzenstatusDisabledSleep 2>/dev/null)" == 1 ]] && SLEEP_OFF=1

system_state() {
    if (( SLEEP_OFF )) && [[ "$(pmset -g 2>/dev/null)" =~ 'SleepDisabled[[:space:]]+1' ]]; then
        echo "/usr/bin/pmset disablesleep 0;"
    fi
    for rule in $RULES; do
        [[ -e "$rule" ]] && echo "/bin/rm -f $rule;"
    done
    if [[ -e "$GPU_ARM_PLIST" ]]; then
        echo "/bin/launchctl bootout system/$GPU_ARM 2>/dev/null; /bin/rm -f $GPU_ARM_PLIST;"
    fi
}

UNDO="$(system_state)"
if [[ -n "$UNDO" ]]; then
    echo "▸ Putting sleep, the closed-lid rule and the GPU service back (asks for your admin password)…"
    osascript -e "do shell script \"${UNDO//$'\n'/ }\" with administrator privileges with prompt \"RyzenStatus uninstaller\"" >/dev/null || true
    if [[ -n "$(system_state)" ]]; then
        echo "✗ These could not be put back, so RyzenStatus was not removed. Run this again and type the password:"
        system_state | sed 's/^/  /'
        exit 1
    fi
fi

echo "▸ Resetting permissions (Accessibility, Screen Recording)…"
tccutil reset All "$BUNDLE" >/dev/null 2>&1 || true

echo "▸ Removing app, preferences and saved state…"
# The New File extension's switch in System Settings: macOS only finds the
# extension while the app is there.
pluginkit -e ignore -i "$BUNDLE.finder-new-file" >/dev/null 2>&1 || true
rm -rf "$APP" "$LEGACY_APP"
defaults delete "$BUNDLE" >/dev/null 2>&1 || true
rm -f "$HOME/Library/Preferences/$BUNDLE.plist"
# The menu the New File extension of the Finder reads.
defaults delete "$BUNDLE.finder-new-file-menu" >/dev/null 2>&1 || true
rm -rf "$HOME/Library/Saved Application State/$BUNDLE.savedState"
# the private data container (PrivateFileStore) holds the
# clipboard history, shelf items, scratchpad and snippet library — the
# most important leftover for an uninstaller that promises a clean sweep.
rm -rf "$HOME/Library/Application Support/$BUNDLE"
# Recent and copied captures, and what macOS keeps of the app's network use.
rm -rf "$HOME/Library/Caches/$BUNDLE" "$HOME/Library/HTTPStorages/$BUNDLE"
rm -f "$HOME/Library/HTTPStorages/$BUNDLE.binarycookies"

if [[ -e "$APP" || -e "$LEGACY_APP" ]]; then
    echo "✗ Everything else is gone, but the app could not be deleted. Drag it from Applications to the Trash."
    exit 1
fi

echo "✓ RyzenStatus fully removed."
