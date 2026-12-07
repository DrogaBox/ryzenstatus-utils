// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// An app's pan as AppKit's own circular slider, the macOS control for a
/// value turned around a dial. Twelve o'clock is centre, the left half pans
/// left and the right half right; a double-click brings it back to centre.
struct MixerPanControl: NSViewRepresentable {
    /// −1 (left) … 0 … +1 (right).
    @Binding var value: Double
    let strings: MixerPanStrings
    let appName: String

    func makeNSView(context: Context) -> CenteringCircularSlider {
        let slider = CenteringCircularSlider()
        slider.sliderType = .circular
        slider.controlSize = .mini
        // A circular slider runs clockwise from twelve o'clock back to it.
        // See `Self.pan(dial:)` for how that maps onto left and right.
        slider.minValue = 0
        slider.maxValue = Self.dialTurn
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.onDoubleClick = { [weak coordinator = context.coordinator] in coordinator?.centre() }
        slider.setContentHuggingPriority(.required, for: .horizontal)
        update(slider)
        return slider
    }

    func updateNSView(_ slider: CenteringCircularSlider, context: Context) {
        context.coordinator.parent = self
        update(slider)
    }

    private func update(_ slider: CenteringCircularSlider) {
        let clamped = MixerBalance.sanitized(value)
        if abs(Self.pan(dial: slider.doubleValue) - clamped) > 0.0005 {
            slider.doubleValue = Self.dial(pan: clamped)
        }
        let reading = strings.reading(MixerBalance.displayValue(clamped))
        slider.toolTip = "\(strings.pan): \(reading). \(strings.resetHint)"
        slider.setAccessibilityLabel("\(strings.pan): \(appName)")
        slider.setAccessibilityValueDescription(reading)
    }

    /// One full turn of the dial. A quarter turn is all the way to one side.
    static let dialTurn: Double = 4

    /// The pan a dial position stands for: twelve o'clock is centre, three
    /// o'clock full right, nine o'clock full left, and the lower half holds
    /// at the nearest side.
    static func pan(dial: Double) -> Double {
        let position = dial.isFinite ? dial.truncatingRemainder(dividingBy: dialTurn) : 0
        let turn = position < 0 ? position + dialTurn : position
        if turn <= dialTurn / 2 { return min(turn, 1) }
        return max(turn - dialTurn, -1)
    }

    /// Where the dial points for a pan.
    static func dial(pan: Double) -> Double {
        let clamped = MixerBalance.sanitized(pan)
        return clamped >= 0 ? clamped : dialTurn + clamped
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject {
        var parent: MixerPanControl

        init(parent: MixerPanControl) { self.parent = parent }

        @objc func changed(_ sender: NSSlider) {
            let pan = MixerPanControl.pan(dial: sender.doubleValue)
            // The lower half holds at the side it came from.
            let held = MixerPanControl.dial(pan: pan)
            if abs(held - sender.doubleValue) > 0.0005 { sender.doubleValue = held }
            parent.value = MixerBalance.isCentred(pan) ? 0 : pan
        }

        func centre() {
            parent.value = 0
        }
    }
}

/// A circular slider that reports a double-click, which the pan control
/// uses to return to centre.
final class CenteringCircularSlider: NSSlider {
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            doubleValue = 0
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }
}
