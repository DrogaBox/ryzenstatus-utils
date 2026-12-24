// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Level controls follow the wheel itself, whatever natural scrolling and the
/// app's own scroll direction say.
enum WheelDirectionMarkTests {
    private static func notch(_ delta: Int32, natural: Bool, sideways: Bool = false) -> CGEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                            wheel1: sideways ? 0 : delta, wheel2: sideways ? delta : 0, wheel3: 0)!
        event.setIntegerValueField(ScrollWheelSupport.directionInvertedField, value: natural ? 1 : 0)
        return event
    }

    static func run(_ suite: TestSuite) {
        for natural in [false, true] {
            for (sideways, vertical, horizontal, turns) in [
                (false, true, false, true), (false, false, true, false), (false, false, false, false),
                (true, true, false, false), (true, false, true, true),
            ] {
                let event = notch(1, natural: natural, sideways: sideways)
                ScrollWheelSupport.applyDirection(to: event, isContinuous: false, invertVertical: vertical,
                                                  invertHorizontal: horizontal, horizontalModifier: nil)
                suite.expect(NSEvent(cgEvent: event)?.isDirectionInvertedFromDevice == (natural != turns),
                             "the mark turns with the axis that moves (natural \(natural), sideways \(sideways), inverts \(vertical)/\(horizontal))")
            }
            for inverts in [false, true] {
                for up in [false, true] {
                    // Natural scrolling delivers a notch up as a negative delta.
                    let event = notch(up == natural ? -1 : 1, natural: natural)
                    ScrollWheelSupport.applyDirection(to: event, isContinuous: false, invertVertical: inverts,
                                                      invertHorizontal: false, horizontalModifier: nil)
                    var scroll = SliderScroll()
                    var level = 0.5
                    if case .move(let moved) = scroll.handle(NSEvent(cgEvent: event)!, current: 0.5, range: 0...1) {
                        level = moved
                    }
                    suite.expect(up ? level > 0.5 : level < 0.5,
                                 "a wheel turned \(up ? "up raises" : "down lowers") a level (natural \(natural), inverted \(inverts), level \(level))")
                }
            }
        }
        suite.expect(SourceText.service("SmoothScrollService.swift")
            .contains("invertHorizontal : invertVertical) < 0 {\n            ScrollWheelSupport.toggleDirectionInverted(template)"),
                     "a smooth glide carries the same mark")
    }
}
