// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

// Select backup mode before cleanup and diagnostic arguments can act. Invalid
// backup commands must leave files, input mappings and recovery journals alone.
if let command = SettingsBackupSupport.command(in: CommandLine.arguments) {
    SettingsBackup.runCommandAndExit(command)
}

// The child Super Key leaves behind takes its key mapping back out if the app
// dies without quitting, then exits.
SuperKeyMappingGuard.runIfRequestedAndExit()
// So does the child of mouse acceleration, with the pointer settings.
MouseAccelerationGuard.runIfRequestedAndExit()
// The commands that only look leave here, before anything of the app that may
// be running is written: its preferences, its pointer settings.
DiagnosticCommand.runIfRequestedAndExit()
// Puts the hidden macOS options back, also when the app does not open.
HiddenSettingsCommand.runIfRequestedAndExit()
// A second copy shows the one that runs and leaves here, before it writes a
// preference or touches the pointer, the fans or the power limits.
SingleInstance.claimOrExit()
Defaults.register()
let configuredFeatureKeys = SettingsBackup.applyConfigFileAtLaunch()
// The island's keyboard-light control appears only on a Mac whose built-in
// keyboard backlight the system client can actually drive.
NotchControlItem.keyboardLightIsSupported = { BrightnessService.keyboardLightIsSupported }

// What a copy that died without quitting left of the pointer settings.
MouseAccelerationService.recoverPendingAtLaunch()

if CommandLine.arguments.contains(Uninstaller.argument) {
    Uninstaller.runAndExit()
}

// A developer's check of the island's windows, only in debug builds. A probe
// mode on its own would otherwise launch the whole app, and TCC kills that
// from a shell whose host app lacks a Bluetooth usage description. The
// commands above come first, so `--selftest` beside a probe mode runs the
// selftest, not the probe.
#if DEBUG
if NotchPresentationProbe.isRequested(by: CommandLine.arguments) {
    NotchPresentationProbe.runAndExit()
}
#endif

// Top-level code in main.swift is nonisolated in the Swift 5 language mode, and
// AppDelegate is now @MainActor. This is the program entry point, so the main
// thread is where we are by definition — asserting that isolation is a statement
// of fact here, not a workaround for a diagnostic.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    delegate.configuredFeatureKeys = configuredFeatureKeys
    app.delegate = delegate
    app.run()
}
