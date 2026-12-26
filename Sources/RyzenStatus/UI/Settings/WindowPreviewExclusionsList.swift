// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

struct WindowPreviewExclusionsList: View {
    @ObservedObject private var l10n = L10n.shared
    @State private var apps: [String]
    private let key: String
    private let title: String?
    private let caption: String?
    private let onChange: () -> Void

    init(key: String, title: String? = nil, caption: String? = nil, onChange: @escaping () -> Void = {}) {
        self.key = key
        self.title = title
        self.caption = caption
        self.onChange = onChange
        _apps = State(initialValue: Defaults.sanitizedBundleIdentifierList(
            UserDefaults.standard.stringArray(forKey: key) ?? []))
    }

    private var text: WindowPreviewExclusionStrings {
        FeatureStrings.windowPreviewExclusions(l10n.language)
    }

    var body: some View {
        AppBundleList(title: title ?? text.listTitle,
                      caption: caption ?? text.caption,
                      addTitle: text.addButton,
                      removeLabel: text.removeButton,
                      bundleIDs: apps,
                      reachesEveryApp: true,
                      acceptsExecutables: true,
                      onAdd: { save(apps + [$0]) },
                      onRemove: { bundleID in save(apps.filter { $0 != bundleID }) })
    }

    private func save(_ bundleIDs: [String]) {
        let sanitized = Defaults.sanitizedBundleIdentifierList(bundleIDs)
        UserDefaults.standard.set(sanitized, forKey: key)
        apps = sanitized
        onChange()
    }
}
