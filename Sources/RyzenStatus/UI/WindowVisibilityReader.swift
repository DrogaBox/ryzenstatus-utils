// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// A retained SwiftUI hierarchy does not disappear when its NSWindow closes.
/// Report visibility asynchronously so clients can suspend live previews
/// without changing SwiftUI state during a layout pass.
struct WindowVisibilityReader: NSViewRepresentable {
    /// Counts an open window as visible even with others over it.
    var includeCovered = false
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> WindowVisibilityView {
        WindowVisibilityView(includeCovered: includeCovered)
    }
    func updateNSView(_ view: WindowVisibilityView, context: Context) {
        view.onChange = onChange
        view.reportVisibility()
    }
    static func dismantleNSView(_ view: WindowVisibilityView, coordinator: ()) { view.stop() }
}

final class WindowVisibilityView: NSView {
    var onChange: ((Bool) -> Void)?
    private let includeCovered: Bool
    private var observers: [NSObjectProtocol] = []
    private var pending: DispatchWorkItem?
    private var reported: Bool?

    init(includeCovered: Bool = false) {
        self.includeCovered = includeCovered
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    deinit {
        pending?.cancel()
        stopObserving()
    }

    private func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        if let window {
            // A covered window can close without its occlusion changing.
            let changes = [NSWindow.didChangeOcclusionStateNotification]
                + (includeCovered ? [NSWindow.willCloseNotification] : [])
            observers = changes.map {
                NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
                    self?.reportVisibility()
                }
            }
        }
        reportVisibility()
    }
    override func viewDidHide() { super.viewDidHide(); reportVisibility() }
    override func viewDidUnhide() { super.viewDidUnhide(); reportVisibility() }

    func reportVisibility() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let onChange = self.onChange else { return }
            let visible = !self.isHiddenOrHasHiddenAncestor
                && self.window?.isVisible == true
                && (self.includeCovered || self.window?.occlusionState.contains(.visible) == true)
            guard self.reported != visible else { return }
            self.reported = visible
            onChange(visible)
        }
        pending = work
        DispatchQueue.main.async(execute: work)
    }

    func stop() {
        pending?.cancel()
        pending = nil
        onChange = nil
        stopObserving()
    }
}
