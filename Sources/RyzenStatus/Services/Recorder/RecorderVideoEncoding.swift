// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import VideoToolbox

/// What a recording or a saved video is encoded with.
struct RecorderVideoEncoding {
    /// The codec the person chose. Nil leaves it to the recorder.
    var codec: AVVideoCodecType?
    /// Leaves the graphics card alone and encodes on the processor.
    var softwareOnly = false

    static let automatic = RecorderVideoEncoding()

    static let softwareSpecification: [String: Any] = [
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false,
    ]

    /// The settings of `make` that the writer takes: HEVC, or H.264 where the
    /// recorder does not pick HEVC by itself or this Mac cannot encode it.
    ///
    /// By itself the recorder picks HEVC only where the encoder takes the key
    /// frame limit in seconds. The one of Radeon cards does not, and that
    /// refusal is kept as the sign to stay on H.264: an HEVC encode has hung
    /// the encoder block of such a card, the driver restarted it over and over
    /// and the whole Mac went down with it, for a reason that is not known
    /// yet. HEVC has a limit in frames to go with (`VideoKeyFrameLimit`), but
    /// there it is only for somebody who asked for HEVC. Not even the one
    /// frame of `hevcEncodes` is tried otherwise.
    func settings(canApply: ([String: Any]) -> Bool,
                  hevcEncodes: () -> Bool,
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
        func wanted(_ codec: AVVideoCodecType) -> [String: Any] {
            var settings = make(codec)
            if softwareOnly { settings[AVVideoEncoderSpecificationKey] = Self.softwareSpecification }
            return settings
        }
        if codec != .h264 {
            let hevc = wanted(.hevc)
            let taken = codec == .hevc
                ? VideoKeyFrameLimit.accepted(hevc, canApply: canApply)
                : (canApply(hevc) ? hevc : nil)
            if let taken, hevcEncodes() { return taken }
        }
        return VideoKeyFrameLimit.accepted(wanted(.h264), canApply: canApply)
    }
}
