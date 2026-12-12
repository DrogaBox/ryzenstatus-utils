// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Martial
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// File Transcription's page: the drop target, the model and the choices,
/// then the files at work and those done. A double-click on a done file, or
/// its Open button, shows its text in the reader.
///
/// HIG, Settings: a grouped form of native controls, one section per topic,
/// like the other pages of this window; no custom cards.
struct FileTranscriptionView: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var queue = FileTranscriptionQueue.shared
    @AppStorage(DefaultsKey.fileTranscriptionLanguage) private var language = FileTranscriptionLanguage.auto.rawValue
    @AppStorage(DefaultsKey.fileTranscriptionFormats) private var formats = "md"
    @AppStorage(DefaultsKey.fileTranscriptionUsesFolder) private var usesFolder = false
    @AppStorage(DefaultsKey.fileTranscriptionFolder) private var folder = ""
    @AppStorage(DefaultsKey.fileTranscriptionNotifies) private var notifies = true

    private var text: FileTranscriptionStrings { FileTranscriptionStrings.strings(l10n.language) }
    private var active: [FileTranscriptionJob] { queue.jobs.filter(\.stage.isActive) }
    private var finished: [FileTranscriptionJob] {
        queue.jobs.filter { !$0.stage.isActive }.sorted { ($0.finished ?? $0.added) > ($1.finished ?? $1.added) }
    }

    var body: some View {
        Form {
            Section {
                FileTranscriptionDropTarget(text: text, enabled: queue.isEnabled)
                Text(text.pageIntro)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(text.engineTitle) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(text.engineLocal, systemImage: "cpu")
                    Text(text.engineLocalDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                FileTranscriptionModelRow(text: text)
                Picker(text.languageTitle, selection: $language) {
                    ForEach(FileTranscriptionLanguage.ordered(in: l10n.language), id: \.rawValue) { choice in
                        Text(choice.name(in: l10n.language, automatic: text.languageAuto)).tag(choice.rawValue)
                    }
                }
            }

            Section {
                Picker(text.outputTitle, selection: $usesFolder) {
                    Text(text.outputBeside).tag(false)
                    Text(text.outputFolder).tag(true)
                }
                if usesFolder {
                    HStack {
                        Text(folder.isEmpty ? "—" : (folder as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(text.chooseFolder) { chooseFolder() }
                    }
                }
                HStack {
                    Text(text.formatsTitle)
                    Spacer()
                    ForEach(FileTranscriptionOutput.Kind.allCases, id: \.self) { kind in
                        Toggle(".\(kind.rawValue)", isOn: binding(for: kind))
                            .toggleStyle(.checkbox)
                    }
                }
                Toggle(text.notifyTitle, isOn: $notifies)
            }

            // HIG, Lists and tables: the files are rows of one list, each
            // with its own determinate progress bar while it runs.
            if !active.isEmpty {
                Section {
                    ForEach(active) { job in FileTranscriptionJobRow(job: job, text: text) }
                } header: {
                    HStack {
                        Text(text.inProgress)
                        Spacer()
                        Button(text.cancelAll) { queue.cancelAll() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }

            Section {
                if finished.isEmpty {
                    Text(text.empty)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(finished) { job in FileTranscriptionJobRow(job: job, text: text) }
                }
            } header: {
                HStack {
                    Text(text.finished)
                    Spacer()
                    if !finished.isEmpty {
                        Button(text.clearList) { queue.clearFinished() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: readingBinding) { reading in
            FileTranscriptionReader(id: reading.id, text: text)
        }
        .onAppear {
            FileTranscriptionPageTracker.isShown = true
            ParakeetModelStore.shared.refresh()
        }
        .onDisappear { FileTranscriptionPageTracker.isShown = false }
    }

    private struct Reading: Identifiable { let id: UUID }

    private var readingBinding: Binding<Reading?> {
        Binding(get: { queue.reading.map(Reading.init) }, set: { queue.reading = $0?.id })
    }

    private func binding(for kind: FileTranscriptionOutput.Kind) -> Binding<Bool> {
        Binding(get: { FileTranscriptionOutput.kinds(formats).contains(kind) }, set: { on in
            var kinds = FileTranscriptionOutput.kinds(formats)
            if on { kinds.append(kind) } else { kinds.removeAll { $0 == kind } }
            // At least one file: the last box cannot be unticked.
            guard !kinds.isEmpty else { return }
            formats = FileTranscriptionOutput.stored(kinds)
        })
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}

/// Where files are dropped, with a Choose Files button for those who do not
/// drag.
///
/// HIG, Drag and drop: the destination highlights while a drag is over it,
/// and says so when nothing in the drop can be used. The dashed outline is
/// the system's usual sign for a drop well; no colors beyond the accent.
struct FileTranscriptionDropTarget: View {
    let text: FileTranscriptionStrings
    let enabled: Bool
    @State private var targeted = false
    @State private var refused = false

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: refused ? "xmark.circle" : "arrow.down.doc")
                .font(.system(size: 28))
                .foregroundStyle(refused ? Color.red : (targeted ? Color.accentColor : Color.secondary))
            Text(refused ? text.dropRefused : text.dropTitle)
                .font(.headline)
                .foregroundStyle(refused ? Color.red : Color.primary)
            Text(FileTranscriptionRules.shownFormats.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(text.chooseFiles) { choose() }
                .disabled(!enabled)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(targeted ? 0.10 : 0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(0.5),
                              style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: targeted ? [] : [6, 4]))
        )
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text.dropTitle)
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            guard enabled else { return false }
            load(providers)
            return true
        }
    }

    private func choose() {
        guard let urls = FileTranscriptionPanel.choose(), !urls.isEmpty else { return }
        added(FileTranscriptionQueue.shared.add(urls))
    }

    private func load(_ providers: [NSItemProvider]) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.withLock { urls.append(url) } }
                group.leave()
            }
        }
        group.notify(queue: .main) { added(FileTranscriptionQueue.shared.add(urls)) }
    }

    private func added(_ count: Int) {
        guard count == 0 else { return }
        refused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { refused = false }
    }
}

/// Parakeet on this Mac: Download (with its size), the download's progress
/// and Cancel, or Remove once it is here. Nothing downloads but from here.
private struct FileTranscriptionModelRow: View {
    let text: FileTranscriptionStrings
    @ObservedObject private var store = ParakeetModelStore.shared
    @State private var confirmingRemoval = false

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                switch store.state {
                case .installed:
                    Label(text.modelReady, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Button(text.modelRemove, role: .destructive) { confirmingRemoval = true }
                case let .downloading(progress, _, _):
                    // HIG, Progress indicators: determinate, since the
                    // download's size is known.
                    ProgressView(value: progress)
                        .frame(maxWidth: 200)
                    Text(String(format: text.modelDownloading, Int(progress * 100)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(text.cancel) { store.cancel() }
                case .verifying:
                    ProgressView().controlSize(.small)
                    Text(text.modelVerifying)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(text.cancel) { store.cancel() }
                case .notInstalled, .failed:
                    Label(text.modelMissing, systemImage: "arrow.down.circle")
                    Spacer()
                    Button(String(format: text.modelDownload, Self.size(store.totalBytes))) { store.install() }
                }
            }
            if case let .failed(error) = store.state {
                Text(text.storeFailure(error, size: Self.size))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !isInstalled {
                Text(text.modelSource)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .confirmationDialog(text.modelRemoveConfirm, isPresented: $confirmingRemoval) {
            Button(text.modelRemove, role: .destructive) { store.delete() }
            Button(text.cancel, role: .cancel) {}
        }
    }

    private var isInstalled: Bool {
        if case .installed = store.state { return true }
        return false
    }
}

/// One file: its name and length, then where it stands, with what can be
/// done about it.
private struct FileTranscriptionJobRow: View {
    let job: FileTranscriptionJob
    let text: FileTranscriptionStrings
    @ObservedObject private var queue = FileTranscriptionQueue.shared

    private var isVideo: Bool {
        ["mp4", "m4v", "mov", "webm", "mkv", "3gp", "3g2"].contains(job.source.pathExtension.lowercased())
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: isVideo ? "film" : "waveform")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(job.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let duration = job.duration {
                        Text(FileTranscriptionRules.clock(duration))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                status
            }
            Spacer(minLength: 8)
            actions
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if job.stage == .done { queue.reading = job.id } }
    }

    @ViewBuilder
    private var status: some View {
        switch job.stage {
        case .queued:
            caption(text.stageQueued)
        case .waitingForModel:
            caption(text.stageWaitingForModel, color: .orange)
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                caption(text.stageLoading)
            }
        case .transcribing:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 8) {
                    ProgressView(value: queue.progress)
                        .frame(maxWidth: 180)
                    caption("\(text.stageTranscribing) \(Int(queue.progress * 100)) %" + remaining(now: context.date))
                }
            }
        case .writing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                caption(text.stageWriting)
            }
        case .done:
            VStack(alignment: .leading, spacing: 1) {
                caption(doneLine)
                if job.usedFallbackFolder { caption(text.fallbackNote, color: .orange) }
            }
        case let .failed(failure):
            caption(text.failure(failure), color: .red)
        case .cancelled:
            caption(text.stageCancelled)
        }
    }

    private var doneLine: String {
        var parts: [String] = []
        if let words = job.words { parts.append(String(format: text.doneWords, words)) }
        if let seconds = job.processingSeconds {
            parts.append(String(format: text.doneIn, FileTranscriptionRules.clock(seconds)))
        }
        return parts.joined(separator: " · ")
    }

    private func remaining(now: Date) -> String {
        guard let started = job.started,
              let left = FileTranscriptionRules.remaining(fraction: queue.progress,
                                                         elapsed: now.timeIntervalSince(started))
        else { return "" }
        return " · " + String(format: text.stageRemaining, FileTranscriptionRules.clock(left))
    }

    private func caption(_ string: String, color: Color = .secondary) -> some View {
        Text(string)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var actions: some View {
        if job.stage.isActive {
            Button { queue.cancel(job.id) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(text.cancel)
                .accessibilityLabel(text.cancel)
        } else {
            HStack(spacing: 6) {
                if job.stage == .done {
                    Button(text.open) { queue.reading = job.id }
                } else if case let .failed(failure) = job.stage, failure.isRetryable {
                    Button(text.retry) { queue.retry(job.id) }
                } else if job.stage == .cancelled {
                    Button(text.retry) { queue.retry(job.id) }
                }
                Menu {
                    if let first = job.outputs.first, job.stage == .done {
                        Button(text.showInFinder) { NSWorkspace.shared.activateFileViewerSelecting([first]) }
                    } else {
                        Button(text.showInFinder) { NSWorkspace.shared.activateFileViewerSelecting([job.source]) }
                    }
                    Button(text.copyDiagnostic) { FileTranscriptionClipboard.copy(queue.diagnostic(job.id)) }
                    Divider()
                    Button(text.remove, role: .destructive) { queue.remove(job.id) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
    }
}

enum FileTranscriptionClipboard {
    static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

/// A transcription's text: searched, copied whole or as Markdown, or shown
/// in the Finder.
struct FileTranscriptionReader: View {
    let id: UUID
    let text: FileTranscriptionStrings
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var queue = FileTranscriptionQueue.shared
    @State private var query = ""
    @State private var copied: String?
    @State private var document: FileTranscriptionDocument?

    private var job: FileTranscriptionJob? { queue.job(id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(16)
            Divider()
            if let document {
                passages(document)
            } else {
                Text(text.textMissing)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
                .padding(12)
        }
        .frame(minWidth: 620, idealWidth: 720, minHeight: 460, idealHeight: 620)
        .onAppear { document = queue.document(id) }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job?.name ?? "")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(meta)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // HIG, Search fields: the system's search field, filtering the
            // passages as one types.
            FileTranscriptionSearchField(placeholder: text.search, text: $query)
                .frame(width: 200)
        }
    }

    private var meta: String {
        guard let job else { return "" }
        var parts: [String] = []
        if let duration = job.duration { parts.append(FileTranscriptionRules.clock(duration)) }
        if let words = job.words { parts.append(String(format: text.doneWords, words)) }
        if let language = job.heardLanguage { parts.append(language.uppercased()) }
        parts.append(text.engineLocal)
        return parts.joined(separator: " · ")
    }

    private func passages(_ document: FileTranscriptionDocument) -> some View {
        let blocks = FileTranscriptionFormat.paragraphs(document.segments)
        let needle = query.trimmingCharacters(in: .whitespaces)
        let shown = needle.isEmpty ? blocks : blocks.filter {
            $0.text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let labels = FileTranscriptionQueue.labels(for: document, text, at: job?.finished ?? Date())
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, block in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(FileTranscriptionFormat.timestamp(block.start))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            if let who = document.name(of: block.speaker, voice: labels.voice) {
                                Text(who).font(.caption.weight(.semibold))
                            }
                            Text(highlighted(block.text, needle))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func highlighted(_ string: String, _ needle: String) -> AttributedString {
        var attributed = AttributedString(string)
        guard !needle.isEmpty else { return attributed }
        var searchRange = attributed.startIndex..<attributed.endIndex
        while let found = attributed[searchRange].range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            attributed[found].backgroundColor = Color(nsColor: .findHighlightColor)
            searchRange = found.upperBound..<attributed.endIndex
        }
        return attributed
    }

    private var footer: some View {
        HStack {
            if let document, let job {
                let labels = FileTranscriptionQueue.labels(for: document, text, at: job.finished ?? Date())
                Button(text.copyAll) {
                    FileTranscriptionClipboard.copy(FileTranscriptionFormat.text(document, labels: labels))
                    flash(text.copyAll)
                }
                Button(text.copyMarkdown) {
                    FileTranscriptionClipboard.copy(FileTranscriptionFormat.markdown(document, fileName: job.name,
                                                                                    labels: labels))
                    flash(text.copyMarkdown)
                }
                if let first = job.outputs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                    Button(text.showInFinder) { NSWorkspace.shared.activateFileViewerSelecting([first]) }
                }
            }
            if copied != nil {
                Label(text.copied, systemImage: "checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(text.close) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func flash(_ what: String) {
        copied = what
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = nil }
    }
}

/// NSSearchField in SwiftUI: the native search field, with its magnifier
/// and clear button.
private struct FileTranscriptionSearchField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = placeholder
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}
