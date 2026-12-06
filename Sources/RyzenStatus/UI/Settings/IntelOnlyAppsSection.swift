// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// Lists apps whose bundled Intel code misbehaves on AMD processors and links
/// the fixes for each kind. Detection only: the app never patches, re-signs
/// or otherwise touches what it finds. The scan reads thousands of files, so
/// it runs only when the button is pressed.
struct IntelOnlyAppsSection: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var scan = IntelOnlyCodeScan.shared

    private var s: IntelOnlyCodeStrings { l10n.intelOnlyCode }

    var body: some View {
        Section {
            Text(s.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            controls

            switch scan.state {
            case .idle:
                Text(s.scanHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .scanning:
                EmptyView()
            case .finished(let result):
                if result.apps.isEmpty {
                    Text(s.emptyState)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(result.apps) { app in
                        appRow(app)
                    }
                    fixRows(for: result.apps.reduce(into: Set<IntelOnlyCodeKind>()) { $0.formUnion($1.kinds) })
                }
            }
        } header: {
            Text(s.title)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                scan.start()
            } label: {
                Label(s.scanButton, systemImage: "magnifyingglass")
            }
            .buttonStyle(.bordered)
            .disabled(scan.isScanning)

            if case .scanning(let checked) = scan.state {
                ProgressView().controlSize(.small)
                Text(String(format: s.checkedFormat, checked))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button(s.cancelButton) {
                    scan.cancel()
                }
            } else {
                Spacer()
            }
        }
    }

    private func appRow(_ app: IntelOnlyCodeScanner.App) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                ForEach(IntelOnlyCodeKind.allCases.filter { app.kinds.contains($0) }, id: \.self) { kind in
                    Text(kindLabel(kind))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(app.relativeFilePaths, id: \.self) { path in
                    Text(path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(path)
                }
            }
            Spacer(minLength: 12)
            Button(s.revealInFinder) {
                NSWorkspace.shared.activateFileViewerSelecting(app.revealTargets)
            }
            .help(app.url.path)
        }
        .padding(.vertical, 1)
    }

    @ViewBuilder
    private func fixRows(for kinds: Set<IntelOnlyCodeKind>) -> some View {
        let fixes = IntelOnlyCodeScanner.fixes(for: kinds, fixupLoaded: scan.fixupLoaded)
        if !fixes.isEmpty {
            Text(s.fixHeader)
                .font(.subheadline.weight(.semibold))
        }
        ForEach(fixes, id: \.self) { fix in
            switch fix {
            case .fixupLoaded:
                Label(s.fixupLoaded, systemImage: "checkmark.circle")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            case .intelMKLFixup:
                fixLink("IntelMKLFixup", url: IntelOnlyCodeScan.fixupURL, detail: s.fixupDescription)
            case .fastMemoryNote:
                Text(s.fastMemoryNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .friendlyAMD:
                fixLink("FriendlyAMD", url: IntelOnlyCodeScan.friendlyAMDURL, detail: s.friendlyAMDDescription)
            }
        }
    }

    private func fixLink(_ name: String, url: URL, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Link(name, destination: url)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func kindLabel(_ kind: IntelOnlyCodeKind) -> String {
        switch kind {
        case .mklProcessorCheck: return s.kindMKL
        case .intelFastMemory: return s.kindFastMemory
        }
    }
}
