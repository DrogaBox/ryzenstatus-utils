// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

extension ReadmeRender {
    @MainActor
    static func prepareDefaults() {
        // What the app registers at launch: which features come installed,
        // and every setting's default.
        Defaults.register()
        let defaults = UserDefaults.standard
        defaults.set(AppLanguage.enUS.rawValue, forKey: DefaultsKey.language)
        defaults.set(["en-US"], forKey: "AppleLanguages")
        defaults.set(true, forKey: DefaultsKey.fanCurvesEditorEnabled)
        // The island and its companion switched on, as in the pictures. The
        // island's own window stays down: NotchService.syncWithPreferences
        // is held in the renderer's copy.
        defaults.set(true, forKey: DefaultsKey.notchEnabled)
        defaults.set(true, forKey: DefaultsKey.notchMascotEnabled)
        // The System tab without the one-time menu bar hint and without the
        // connected-devices row, which would read this Mac's own USB devices.
        defaults.set(false, forKey: DefaultsKey.menuBarSeparateMetricsCaptionVisible)
        defaults.set(false, forKey: DefaultsKey.monitorSysConnectedDevices)
        L10n.shared.language = .enUS
    }

    /// Sample values on the models the views read. Set again before every
    /// shot: a view's appearance may reset part of them.
    @MainActor
    static func applySampleState() {
        SystemMonitor.shared.snapshot = SampleData.systemSnapshot()

        let controls = AmdPowerControlsModel.shared
        controls.cppcSupported = true
        controls.cpbSupported = true
        controls.cppcActiveMode = true
        controls.corePerformanceBoost = true
        controls.ppmEnabled = true
        controls.lpmEnabled = false
        controls.privilegeWarning = nil
        controls.packagePowerHistory = SampleData.packagePower
        controls.packageTempHistory = SampleData.packageTemperature

        let autoEpp = AutoEppService.shared
        autoEpp.isActive = true
        autoEpp.canRun = true
        autoEpp.writesTakeEffect = true
        autoEpp.currentCPULoad = 9
        autoEpp.currentEPP = 255
        autoEpp.currentTarget = L10n.shared.amdPower.perfEco

        let fans = FanCurveController.shared
        fans.kextMissing = false
        fans.isLoadingFans = false
        fans.privilegeError = nil
        fans.customCurves = SampleData.curves()
        fans.fans = SampleData.fans()
    }

    /// READMERENDER_ONLY=name.png[,name.png] renders just those images.
    static func wanted(_ url: URL) -> Bool {
        guard let only = ProcessInfo.processInfo.environment["READMERENDER_ONLY"], !only.isEmpty else { return true }
        return only.split(separator: ",").contains { $0 == url.lastPathComponent }
    }

    @MainActor
    static func renderAll(into directory: URL) {
        func url(_ name: String) -> URL { directory.appendingPathComponent(name) }
        renderPanel(section: .system, to: url("panel-system.png"))
        renderPanel(section: .amdPower, to: url("panel-amd-power.png"))
        renderSettings(to: url("settings-features.png")) { $0.page = .features }
        renderSettings(to: url("settings-menu-bar.png")) {
            $0.request(FeatureSettingsDestination(.general, sectionAnchor: .panelConfiguration))
        }
        // Wide enough for the editor's three columns: sections, options, preview.
        renderSettings(to: url("settings-island-content.png"), size: NSSize(width: 1400, height: 860)) {
            $0.request(FeatureSettingsDestination(notch: .module(.timer)))
        }
        // Ends below the second row of styles: the third row's longest name
        // wraps at this width.
        renderSettings(to: url("settings-companion.png"), size: NSSize(width: 1100, height: 766)) {
            $0.page = .notch
            $0.notchCompanion = true
        }
        // Tall enough for the page from its header through the curve editor.
        renderSettings(to: url("settings-fans.png"), size: NSSize(width: 1100, height: 1160)) { $0.page = .fans }
    }

    // MARK: Menu bar panel

    @MainActor
    static func renderPanel(section: PanelSectionID, to url: URL) {
        guard wanted(url) else { return }
        applySampleState()
        MenuPanelFocus.shared.focus(section)
        let root = MenuPanelView()
            .background(PopoverBackground())
        let host = NSHostingView(rootView: root)
        let window = ReadmeWindow(contentRect: NSRect(origin: offscreenOrigin, size: NSSize(width: 332, height: 900)),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.colorSpace = .sRGB
        window.contentView = host
        settle(1.5)
        applySampleState()
        settle(0.5)
        window.setContentSize(host.fittingSize)
        settle(0.8)
        write(host, to: url)
    }

    // MARK: Settings window

    @MainActor
    static func renderSettings(to url: URL, size: NSSize = NSSize(width: 1100, height: 860),
                               scrollShortOfEnd: CGFloat? = nil,
                               navigate: (SettingsRouter) -> Void) {
        guard wanted(url) else { return }
        applySampleState()
        SettingsWindowContent.shared.set(true)
        SettingsRouter.shared.page = .general
        navigate(SettingsRouter.shared)
        let host = NSHostingController(rootView: SettingsWindowRoot().environment(\.controlActiveState, .key))
        let window = ReadmeSettingsWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = L10n.shared.s.settingsTitle
        window.colorSpace = .sRGB
        window.setContentSize(size)
        window.setFrameOrigin(offscreenOrigin)
        settle(2)
        applySampleState()
        guard let frameView = window.contentView?.superview else { fatalError("no frame view") }
        // The sidebar holds the focus, as after a click on a page: its
        // selection draws in the accent color.
        if let outline = firstView(of: NSOutlineView.self, in: frameView) { window.makeFirstResponder(outline) }
        settle(0.8)
        if let shortOfEnd = scrollShortOfEnd { scrollPage(in: frameView, shortOfEnd: shortOfEnd) }
        settle(0.5)
        dumpGlassViews(frameView, label: url.lastPathComponent)
        applySampleState()
        settle(0.3)
        write(frameView, to: url)
    }
}

extension ReadmeRender {
    static func firstView<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews { if let match = firstView(of: type, in: child) { return match } }
        return nil
    }

    /// Scrolls the page's own scroll view (the largest one) to `shortOfEnd`
    /// points above its end.
    @MainActor
    static func scrollPage(in root: NSView, shortOfEnd: CGFloat) {
        var scrollViews: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView { scrollViews.append(scroll) }
            view.subviews.forEach(visit)
        }
        visit(root)
        guard let page = scrollViews.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let document = page.documentView else { return }
        let clip = page.contentView
        let end = max(0, document.frame.height - clip.bounds.height)
        let y = document.isFlipped ? max(0, end - shortOfEnd) : min(end, shortOfEnd)
        clip.scroll(to: NSPoint(x: 0, y: y))
        page.reflectScrolledClipView(clip)
    }
}

/// The popover's dark material, as a flat fill: behind-window blur has nothing
/// to blur outside the screen.
struct PopoverBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(red: 48 / 255, green: 48 / 255, blue: 50 / 255))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
    }
}
