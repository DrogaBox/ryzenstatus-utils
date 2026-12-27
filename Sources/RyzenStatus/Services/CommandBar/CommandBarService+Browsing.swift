// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Home, the categories and what each one lists.
extension CommandBarService {
    /// Puts text in the field and leaves the bar open, so the person can finish
    /// typing what a saved search needs.
    func prefill(_ text: String) {
        if !isVisible { show() }
        query = text
    }

    /// Walks the chips with the arrow keys. Only while the field is empty:
    /// with text in it the same keys belong to the caret, and taking them
    /// would make the field unusable for editing what was typed.
    ///
    /// Returns whether it handled the key, so the caller can pass it on.
    @discardableResult
    func moveCategory(_ delta: Int) -> Bool {
        guard case .search = mode,
              query.trimmingCharacters(in: .whitespaces).isEmpty,
              !categoryChips.isEmpty else { return false }
        // Home is the first stop, so the row of chips and the walk agree.
        var stops: [CommandBarSource?] = [nil]
        stops.append(contentsOf: categoryChips.map { Optional($0) })
        let current = stops.firstIndex(where: { $0 == activeCategory }) ?? 0
        let next = (current + delta % stops.count + stops.count) % stops.count
        setCategory(stops[next])
        return true
    }

    /// Shows the list on a collapsed field for the rest of this opening.
    /// Returns whether it handled the key, so the caller can pass it on.
    @discardableResult
    func peekHome() -> Bool {
        guard case .search = mode, isCompactHome, !isPeekingHome else { return false }
        isPeekingHome = true
        refreshResults()
        return true
    }

    /// Back to the unfiltered bar: clears whatever was typed and leaves the
    /// category. What the no-results state offers, so an empty category is
    /// never a room without a door.
    func goHome() {
        if !query.isEmpty { query = "" }
        if activeCategory != nil { setCategory(nil) }
    }

    /// The emoji grid's own door, from the row the search offers: the query
    /// that found the door is left at the threshold, so the grid opens as the
    /// full browse instead of a search-results list.
    func openEmojiGrid() {
        if !isVisible { show() }
        query = ""
        setCategory(.emoji)
    }

    func setCategory(_ source: CommandBarSource?) {
        guard activeCategory != source else { return }
        activeCategory = source
        selectedID = nil
        lastRankedQuery = nil
        refreshResults()
    }
    /// Whether a category is worth a chip.
    ///
    /// The three that come from background loads are decided by whether they
    /// COULD have rows, not by whether the rows have arrived: asking the
    /// arrays would draw a short row of chips and then grow it a moment later,
    /// moving every chip under whoever was already reaching for one. The rest
    /// are built synchronously, so they answer with the same filter the
    /// content path applies, hidden rows included.
    func categoryHasContent(_ source: CommandBarSource) -> Bool {
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        switch source {
        case .apps, .macSettings:
            // Every Mac has applications and Settings panes; the scan only
            // decides when.
            return true
        case .windows:
            return (AppFeature.switcher.isAvailable || AppFeature.windowLayout.isAvailable)
                && Permissions.shared.accessibility
        case .menus:
            return Permissions.shared.accessibility
                && NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    != Bundle.main.bundleIdentifier
        case .clipboard:
            return !categoryContent(source, bar: bar, limit: 1).isEmpty
        case .emoji:
            let hidden = hiddenCache
            return emojiEntries.contains { !hidden.contains($0.stableKey) }
        case .actions:
            // The same rule the content path applies: a chip that answered
            // with a narrower filter than the list behind it would hide a
            // category the list still has rows for.
            let hidden = hiddenCache
            return catalog.contains {
                CommandBarPreferences.isActionRow($0.id, disabled: disabledCache)
                    && !hidden.contains($0.stableKey)
            }
        case .settingsPages, .snippets, .folders, .links:
            // Asked once per chip on every pass with an empty field, so it
            // stops at the first row that qualifies instead of copying the
            // catalog once per source.
            let hidden = hiddenCache
            return catalog.contains {
                CommandBarPreferences.source(ofRowID: $0.id) == source
                    && !hidden.contains($0.stableKey)
            }
        case .killProcess:
            return AppFeature.killProcess.isAvailable
        case .quitApps, .uninstallApps, .answers, .calculator, .selection, .files:
            return false
        }
    }

    /// Every row of one kind, the whole point of drilling in: no caps, no
    /// guesses, everything the bar knows of that kind.
    func categoryContent(_ source: CommandBarSource,
                                 bar: CommandBarFeatureStrings,
                                 limit: Int = 60) -> [CommandBarEntry] {
        let hidden = hiddenCache
        let rows: [CommandBarEntry]
        switch source {
        case .actions:
            rows = catalog.filter {
                CommandBarPreferences.isActionRow($0.id, disabled: disabledCache)
            }
        case .apps: rows = appEntries
        case .macSettings: rows = macSettingsEntries
        case .windows: rows = windowEntries
        case .menus: rows = menuEntries
        case .emoji: rows = emojiEntries
        case .uninstallApps: rows = uninstallEntries
        case .settingsPages, .snippets, .folders, .links:
            rows = catalog.filter { CommandBarPreferences.source(ofRowID: $0.id) == source }
        case .clipboard:
            rows = CommandBarCatalog.clipboardBrowseEntries(limit: limit, bar: bar) { [weak self] entry in
                self?.paste(entry)
            }
        case .killProcess: rows = killProcessEntries
        case .quitApps, .answers, .calculator, .selection, .files:
            rows = []
        }
        return rows.filter { !hidden.contains($0.stableKey) }
    }

    /// The heading a category shows above its rows, with how many there are.
    func categoryHeading(_ source: CommandBarSource, count: Int) -> String {
        categoryTitle(source) + " · \(count)"
    }

    /// The localized name of a category. Mostly the words the Settings toggles
    /// use, so the two surfaces agree; the two that are written there as a
    /// sentence ("menu commands of the app in front") borrow the short name
    /// the rows themselves carry, because a chip is a label and not a
    /// description.
    func categoryTitle(_ source: CommandBarSource) -> String {
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        switch source {
        case .actions: return bar.sourceActions
        case .apps: return bar.sourceApps
        case .menus: return bar.kindMenu
        case .windows: return bar.sourceWindows
        case .quitApps: return bar.sourceQuitApps
        case .uninstallApps: return L10n.shared.s.uninstallerName
        case .settingsPages: return bar.sourceSettingsPages
        case .macSettings: return bar.sourceMacSettings
        case .snippets: return bar.sourceSnippets
        case .clipboard: return bar.sourceClipboard
        case .emoji: return bar.sourceEmoji
        case .folders: return bar.sourceFolders
        case .answers: return bar.sourceAnswers
        case .calculator: return bar.sourceCalculator
        case .selection: return bar.sourceSelection
        case .files: return bar.sourceFiles
        case .links: return bar.linksTitle
        case .killProcess: return FeatureStrings.killProcess(L10n.shared.language).pageTitle
        }
    }
}
