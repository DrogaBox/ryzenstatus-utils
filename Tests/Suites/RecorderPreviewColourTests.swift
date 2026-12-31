// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation

/// The editor shows a recording in its own colours, and an export keeps the
/// conversion that its reader makes. No frame is drawn here.
enum RecorderPreviewColourTests {
    static func run(_ suite: TestSuite) {
        let shown = AVMutableVideoComposition()
        suite.expect(shown.colorTransferFunction == nil, "a composition says nothing of its colours by itself")
        RecorderComposer.markAsScreenColours(shown)
        suite.expect(shown.colorTransferFunction == kCVImageBufferTransferFunction_sRGB as String
                     && shown.colorPrimaries == AVVideoColorPrimaries_ITU_R_709_2
                     && shown.colorYCbCrMatrix == AVVideoYCbCrMatrix_ITU_R_709_2,
                     "one for the player says that its frames are sRGB")
        suite.expect(SourceText.service("Recorder/RecorderEditorController.swift").contains("forDisplay: true"),
                     "the editor asks for it")
        let exporter = SourceText.service("Recorder/RecorderExporter.swift")
        suite.expect(exporter.contains("RecorderComposer.videoComposition(") && !exporter.contains("forDisplay"),
                     "and an export never does")
    }
}
