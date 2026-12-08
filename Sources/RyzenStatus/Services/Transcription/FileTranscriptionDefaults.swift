// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Martial
// Copyright (C) 2026 RyzenStatus

import Foundation

/// File Transcription's preference keys. The registered ones
/// (`Defaults.registeredDefaults`) follow the person in the settings backup;
/// the chosen folder is this Mac's own and never registered. The feature's
/// on/off is its hub availability, `AppFeature.fileTranscription`.
extension DefaultsKey {
    /// `FileTranscriptionLanguage`.
    static let fileTranscriptionLanguage = "fileTranscriptionLanguage"
    /// `FileTranscriptionOutput.kinds`: "md,txt,srt".
    static let fileTranscriptionFormats = "fileTranscriptionFormats"
    /// On: the texts go into `fileTranscriptionFolder`; off: beside each file.
    static let fileTranscriptionUsesFolder = "fileTranscriptionUsesFolder"
    /// The chosen folder's path. Machine state: not registered.
    static let fileTranscriptionFolder = "fileTranscriptionFolder"
    /// A notice in the island when a file is done or failed.
    static let fileTranscriptionNotifies = "fileTranscriptionNotifies"
}
