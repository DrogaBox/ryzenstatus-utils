// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The selected row and running it.
extension CommandBarService {
    /// Moving past either end comes back around: at the bottom of a short
    /// list, one more press should not feel like the key stopped working.
    func moveSelection(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let next = (selectedIndex + delta) % rows.count
        select(next < 0 ? next + rows.count : next)
    }

    /// Walking the emoji grid: Left and Right step over one tile, Up and Down
    /// jump a whole row — unless the target row stops early, where the walk
    /// keeps to its edge instead of sliding sideways. Unlike the list, the
    /// walk clamps at the ends instead of wrapping, the way the keyboard
    /// reaches through Finder's own icon view.
    func moveSelectionInGrid(_ dx: Int, _ dy: Int, columns: Int) {
        select(CommandBarEmojiTileSize.gridTarget(from: selectedIndex,
                                                  dx: dx, dy: dy,
                                                  columns: columns, count: rows.count))
    }

    /// One vertical press, wherever the bar is. The arrows and ⌃N / ⌃P both
    /// land here: in the grid they move a whole row, and the footer presents
    /// the two pairs together, so one pair must not move by one tile while the
    /// other moves by five.
    func stepSelection(_ direction: Int) {
        switch CommandBarEmojiGridNavigation.verticalStep(
            direction: direction, gridIsNavigable: isEmojiGridNavigable,
            modeIsActions: isActionsMode) {
        case .actions(let step):
            moveActionSelection(step)
        case .grid(let step):
            moveSelectionInGrid(0, step, columns: emojiGridColumns)
        case .list(let step):
            // Home is the empty bar, not a row: Down leaves it only when there
            // is something below, while Up keeps its existing reach.
            if step < 0 || !peekHome() { moveSelection(step) }
        }
    }

    /// Tab reuses a calculator answer or completes the selected search result.
    func completeSelection() {
        guard case .search = mode, let entry = selectedEntry else { return }
        if let completion = entry.reusableExpression {
            if let editor = panel?.firstResponder as? NSTextView, editor.string == query {
                // Native replacement keeps undo and puts the caret after the reused value.
                editor.insertText(completion, replacementRange: NSRange(location: 0, length: (query as NSString).length))
            }
            query = completion
            return
        }
        guard !entry.isAnswer else { return }
        if queryBeforeCompletion == nil { queryBeforeCompletion = query }
        let completion = CommandBarCompletion.completedQuery(
            current: query, title: entry.title, matchTitle: entry.matchTitle)
        completedQuery = completion
        query = completion
    }

    func select(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        selectedIndex = index
        selectedID = rows[index].id
    }

    /// Hover selection, ignored until the pointer really moves. SwiftUI
    /// reports a hover for whatever row slides under a still cursor, and the
    /// list slides on every keystroke, so a resting pointer would keep
    /// stealing the selection back from the keyboard.
    func selectFromHover(_ index: Int) {
        let location = NSEvent.mouseLocation
        guard location != lastPointerLocation else { return }
        lastPointerLocation = location
        select(index)
    }

    var selectedEntry: CommandBarEntry? {
        rows.indices.contains(selectedIndex) ? rows[selectedIndex] : nil
    }

    /// Whether the emoji grid is what the list area shows: the emoji category,
    /// browsed empty or filtered by what is typed. The view reports the column
    /// count on top of this; the arrow keys only walk the grid once it has.
    var isEmojiGridOpen: Bool {
        activeCategory == .emoji
    }

    /// A typed query whose whole result set the emoji catalog produced: the
    /// grid serves it the same way, so a search of emoji looks like the
    /// browsing of them. The browser row itself is not catalog produce — its
    /// title is a bare word, and a grid tile that took it for a glyph would
    /// draw the word "Emoji" the size of an emoji.
    var isEmojiResultSet: Bool {
        activeCategory == nil
            && !rows.isEmpty
            && rows.allSatisfy { $0.id != CommandBarPreferences.emojiBrowserRowID
                                 && (CommandBarSource.emoji.idPrefix.map($0.id.hasPrefix) ?? false) }
    }

    /// Whether the arrow keys walk the tiles: the grid is showing and the
    /// view has reported its geometry.
    var isEmojiGridNavigable: Bool {
        (isEmojiGridOpen || isEmojiResultSet) && emojiGridColumns > 1
    }

    /// Whether the actions list is the thing the arrow keys are walking.
    private var isActionsMode: Bool {
        if case .actions = mode { return true }
        return false
    }

    /// A row by its id, from the catalog first and from what is on screen
    /// otherwise: the clipboard and the calculator build rows that never enter
    /// the index, and ⌘K on one of those used to open an empty list.
    func entry(withID id: String) -> CommandBarEntry? {
        entriesByID[id] ?? rows.first { $0.id == id }
    }

    /// Which letters of a row's title the query literally matched. Empty while
    /// showing suggestions: nothing was typed, so nothing should look matched.
    func highlightOffsets(for entry: CommandBarEntry) -> Set<Int> {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard case .search = mode, !trimmed.isEmpty, !entry.isAnswer else { return [] }
        if let emojiQuery = CommandBarSearch.emojiQuery(from: trimmed) {
            return CommandBarSearch.highlightOffsets(title: entry.title, query: emojiQuery)
        }
        let split = CommandBarSearch.splitTrailingNumber(trimmed)
        return CommandBarSearch.highlightOffsets(title: entry.title,
                                                 query: split.number != nil ? split.text : trimmed)
    }

    func runSelected() {
        switch mode {
        case .actions:
            runSelectedAction()
            return
        case .naming:
            commitName()
            return
        case .capturingShortcut:
            // Return is a combination like any other while listening.
            return
        case .confirm(let id):
            guard let entry = entry(withID: id) else { return }
            finish(entry, value: nil)
        case .uninstallReview(let id):
            switch AppUninstaller.shared.phase {
            case .results: confirmUninstallReview(entryID: id)
            case .done: finishUninstallReview()
            case .empty, .scanning, .removing: break
            }
        case .uninstallHomebrewConfirm(let id):
            confirmUninstallHomebrewRemoval(entryID: id)
        case .argument(let id):
            guard let entry = entry(withID: id), let range = entry.numericRange,
                  let value = CommandBarSearch.argumentValue(query, in: range) else {
                NSSound.beep()
                return
            }
            finish(entry, value: value)
        case .search:
            guard let entry = selectedEntry else {
                // The no-results state promises a way out; Return takes it.
                if !query.isEmpty { query = "" }
                return
            }
            run(entry)
        }
    }

    func run(at index: Int) {
        guard case .search = mode, rows.indices.contains(index) else { return }
        run(rows[index])
    }

    /// Runs the row the person actually clicked, by identity: between the
    /// click and this call the list may have been rebuilt by a background
    /// load, and a position would then point at a different command.
    func run(_ entry: CommandBarEntry, fromClick: Bool) {
        guard case .search = mode, fromClick else { return }
        run(entry)
    }

    func run(_ entry: CommandBarEntry) {
        uninstallFinderRequestID = nil
        if case .needsSetup(_, let page) = entry.trouble {
            hide()
            Task { @MainActor in
                SettingsRouter.shared.page = page
                (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
            }
            return
        }
        if let url = entry.uninstallAppURL {
            beginUninstallReview(appURL: url, entryID: entry.id)
            return
        }
        if entry.confirmationPrompt != nil {
            savedQuery = query
            mode = .confirm(entryID: entry.id)
            refreshPanelLayout()
            return
        }
        if let range = entry.numericRange {
            if let typedNumber {
                finish(entry, value: min(max(typedNumber, range.lowerBound), range.upperBound))
            } else if entry.numericIsOptional {
                finish(entry, value: nil)
            } else {
                savedQuery = query
                mode = .argument(entryID: entry.id)
                query = ""
                refreshPanelLayout()
            }
            return
        }
        finish(entry, value: nil)
    }

    /// Esc in argument or confirm mode returns to the search as it was; in
    /// plain search it closes the bar.
    func stepBack() {
        switch mode {
        case .actions:
            leaveActions()
        case .naming(let entryID):
            aliasWarning = nil
            if let entry = entry(withID: entryID) {
                mode = .actions(entryID: entry.id)
                query = ""
                refreshPanelLayout()
            } else {
                leaveActions()
            }
        case .capturingShortcut(let entryID):
            endCapturingShortcut()
            if let entry = entry(withID: entryID) {
                mode = .actions(entryID: entry.id)
                refreshPanelLayout()
            } else {
                leaveActions()
            }
        case .argument, .confirm:
            mode = .search
            query = savedQuery
            refreshResults()
        case .uninstallReview:
            if case .done = AppUninstaller.shared.phase {
                finishUninstallReview()
            } else {
                let uninstaller = AppUninstaller.shared
                if !uninstaller.isRemoving {
                    uninstaller.reset()
                }
                mode = .search
                query = savedQuery
                refreshResults()
            }
        case .uninstallHomebrewConfirm(let id):
            // Cancelling the Homebrew confirmation returns to the checklist
            // it came from, not all the way home.
            mode = .uninstallReview(entryID: id)
            refreshPanelLayout()
        case .search:
            // A long query typed by mistake should be clearable without
            // throwing the whole session away; then Esc leaves the category,
            // then it puts a peeked list away, and only from home does it
            // close.
            if !query.isEmpty {
                query = ""
            } else if activeCategory != nil {
                setCategory(nil)
            } else if isPeekingHome {
                isPeekingHome = false
                refreshResults()
            } else {
                hide()
            }
        }
    }

    /// Normal insertion and one-off variants share the same learning history.
    func recordUsage(of entry: CommandBarEntry) {
        let now = Date().timeIntervalSince1970
        let typedQuery: String
        switch mode {
        case .argument, .actions:
            typedQuery = CommandBarCompletion.queryForLearning(
                current: savedQuery, beforeCompletion: queryBeforeCompletion)
        default:
            typedQuery = CommandBarCompletion.queryForLearning(
                current: query, beforeCompletion: queryBeforeCompletion)
        }
        let trimmedQuery = typedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let learningQuery = CommandBarSearch.emojiQuery(from: trimmedQuery) ?? trimmedQuery
        if entry.countsUsage, isVisible {
            // Only what is on screen teaches anything: a row run from its own
            // combination was never typed for.
            queryMemoryStep &+= 1
            queryMemory.record(query: learningQuery, id: entry.id, step: queryMemoryStep)
        }
        if entry.countsUsage {
            let stored = UserDefaults.standard.string(forKey: DefaultsKey.commandBarUsage)
            let next = CommandBarUsage.recording(CommandBarUsage.decode(stored),
                                                 id: entry.id,
                                                 now: now)
            UserDefaults.standard.set(CommandBarUsage.encode(next), forKey: DefaultsKey.commandBarUsage)
            usageCache = next
        }
        if entry.countsUsage, isVisible, !learningQuery.isEmpty {
            let prepared = CommandBarQueryHabits.prepare(
                learningQuery, key: habitKey, cache: &preparedHabitQuery)
            if !prepared.isEmpty {
                queryHabitStore.record(preparedQuery: prepared,
                                       resultID: entry.id,
                                       now: now)
                UserDefaults.standard.set(CommandBarQueryHabits.encode(queryHabitStore.store),
                                          forKey: DefaultsKey.commandBarQueryHabits)
            }
        }
    }

    func finish(_ entry: CommandBarEntry, value: Int?) {
        recordUsage(of: entry)
        // Handed over before hiding, which wipes the field and the selection.
        queryWhenRun = query
        selectionWhenRun = selectedText
        guard !entry.keepsBarOpen else {
            entry.run(value)
            return
        }
        farewell = .happy
        hide()
        // Back in the island it hops for what was run, unless the command
        // gives it a reaction of its own, which takes this one's place: it
        // waits a moment for one, as Keep Awake's arrives just after.
        NotchService.shared.reactMascot(.celebrate, after: 0.3)
        entry.run(value)
    }
}
