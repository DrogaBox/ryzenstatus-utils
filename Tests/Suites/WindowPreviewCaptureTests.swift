// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation
import ScreenCaptureKit

/// The second try of a window preview and what stops one. Nothing is captured.
enum WindowPreviewCaptureTests {
    static func run(_ suite: TestSuite) {
        guard let first = image(), let second = image() else { return suite.expect(false, "two images are made") }
        func capture(_ result: Result<CGImage, Error>?, allowed: Bool = true) -> (image: CGImage?, retries: Int) {
            let done = DispatchSemaphore(value: 0)
            var outcome: (image: CGImage?, retries: Int) = (nil, 0)
            Task.detached {
                var retries = 0
                let image = await WindowPreviewProvider.captureScreenshot({ result }, mayRetry: { allowed },
                                                                          retry: { retries += 1; return second })
                outcome = (image, retries)
                done.signal()
            }
            suite.expect(done.wait(timeout: .now() + 5) == .success, "the capture comes back")
            return outcome
        }
        let internalError = SCStreamError(.internalError)
        var outcome = capture(.success(first))
        suite.expect(outcome.image === first && outcome.retries == 0, "a good screenshot is used as it came")
        outcome = capture(.failure(internalError))
        suite.expect(outcome.image === second && outcome.retries == 1,
                     "macOS's internal error is tried once more, the other way")
        outcome = capture(.failure(internalError), allowed: false)
        suite.expect(outcome.image == nil && outcome.retries == 0,
                     "but not when the panel closed or the screen locked meanwhile")
        for refused in [.failure(SCStreamError(.userDeclined)), .failure(CancellationError()), nil] as [Result<CGImage, Error>?] {
            outcome = capture(refused)
            suite.expect(outcome.image == nil && outcome.retries == 0, "nothing else is asked twice")
        }

        // Permission, screen lock and paused apps go together in every place.
        let source = SourceText.service("Switcher/WindowPreviewProvider.swift")
        suite.expect(source.components(separatedBy: "captureIsPaused(").count == 3
                     && source.components(separatedBy: "screenIsInView()").count == 3,
                     "no capture checks only one of the reasons to stop")
        suite.expect(source.contains("guard Self.captureIsAllowed(excludedAppsKey: excludedAppsKey) else { return }\n        cache.insert("),
                     "a capture that lands after the screen locked is neither kept nor shown")
    }

    private static func image() -> CGImage? {
        CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
}
