// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Martial
// Copyright (C) 2026 RyzenStatus

import AppKit
import UniformTypeIdentifiers

/// A file's end in the closed island: "Transcription done · meeting.mp3",
/// or failed. It goes through the island's own notice API
/// (`NotchService.show`) as a capture notice, the event for "a file was
/// made", so it follows the island's Captures switch like a saved
/// screenshot does. Nothing is shown while the page is in front: the line
/// already says it.
enum FileTranscriptionIsland {
    /// Main thread, at a job's end.
    static func tell(_ job: FileTranscriptionJob) {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.fileTranscriptionNotifies), !pageInFront,
              AppFeature.notch.isAvailable
        else { return }
        let text = FileTranscriptionStrings.strings(L10n.shared.language)
        let notice: NotchNotice
        switch job.stage {
        case .done:
            notice = NotchNotice(event: .capture, title: text.noticeDone, detail: job.name, symbol: "text.bubble")
        case .failed:
            notice = NotchNotice(event: .capture, title: text.noticeFailed, detail: job.name,
                                 symbol: "exclamationmark.bubble")
        default:
            return
        }
        NotchService.shared.show(notice)
    }

    /// The Settings window is the key window and shows this feature's page.
    private static var pageInFront: Bool {
        guard NSApp.isActive, let window = NSApp.keyWindow else { return false }
        return FileTranscriptionPageTracker.isShown && window.isVisible
    }
}

/// Whether the page is on screen, set by the page itself.
enum FileTranscriptionPageTracker {
    static var isShown = false
}

/// "Choose Files…": audio, video and folders, several at once.
enum FileTranscriptionPanel {
    static func choose() -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audiovisualContent, .folder]
        return panel.runModal() == .OK ? panel.urls : nil
    }
}
