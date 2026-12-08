// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

// README screenshot renderer. Built and run only by
// Tools/render-readme-images.sh, never part of the app.

import AppKit
import SwiftUI

let outputDirectory = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")

/// Draws every window as the one in use: coloured window buttons and title.
final class ReadmeApplication: NSApplication {
    override var isActive: Bool { true }
}

// Created before anything reads NSApplication.shared, so this class is the app.
let app = ReadmeApplication.shared
app.setActivationPolicy(.accessory)
app.appearance = NSAppearance(named: .darkAqua)

MainActor.assumeIsolated {
    ReadmeRender.prepareDefaults()
    ReadmeRender.renderAll(into: outputDirectory)
}
exit(0)
