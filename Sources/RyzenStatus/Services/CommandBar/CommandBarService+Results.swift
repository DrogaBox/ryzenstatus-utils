// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine

/// What is shown for what was typed.
extension CommandBarService {
    func refreshResults() {
        guard !isTearingDown else { return }
        if searchedClipboardHistory != nil,
           !isEnabled(.clipboard) || mode != .search || (activeCategory != nil && activeCategory != .clipboard) {
            stopClipboardSearch()
        }
        if presentationLifecycle.isLoadingHome {
            rows = []
            sectionTitles = [:]
            categoryChips = []
            isShowingSuggestions = false
            // The panel is on screen for this turn already, so a compact bar
            // has to start collapsed rather than drop its footer a frame later.
            setCompactHome(compactMode)
            return
        }
        if let builtLanguage, builtLanguage != L10n.shared.language {
            rebuildCatalog(index: false)
            rebuildRunningEntries()
        }
        switch mode {
        case .search:
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                let showsBrowse = CommandBarHome.showsBrowseList(
                    compact: compactMode,
                    hasCategory: activeCategory != nil,
                    isPeeking: isPeekingHome)
                if showsBrowse {
                    categoryChips = Self.chipOrder.filter {
                        !disabledCache.contains($0) && categoryHasContent($0)
                    }
                } else {
                    // Skipped, not just hidden: this is the walk of the whole
                    // catalog compact mode exists to avoid.
                    categoryChips = []
                }
                if let category = activeCategory {
                    let bar = FeatureStrings.commandBar(L10n.shared.language)
                    let content = CommandBarService.uniqued(categoryContent(category, bar: bar))
                    let byID = Dictionary(content.map { ($0.id, $0) },
                                          uniquingKeysWith: { first, _ in first })
                    let durableUsage = usageCache.filter { byID[$0.key]?.countsUsage == true }
                    rows = CommandBarUsage.categoryIDs(usage: durableUsage,
                                                       available: content.map(\.id))
                        .compactMap { byID[$0] }
                    sectionTitles = rows.isEmpty
                        ? [:]
                        : [0: categoryHeading(category, count: rows.count)]
                } else if showsBrowse {
                    let suggestions = suggestionRows()
                    rows = suggestions.rows
                    sectionTitles = suggestions.titles
                } else {
                    rows = []
                    sectionTitles = [:]
                }
                isShowingSuggestions = !rows.isEmpty
            } else {
                // Two rows with one id is undefined behaviour in a SwiftUI
                // list: the wrong one gets the click and the selection jumps.
                // The providers are careful, but the list is stitched from six
                // of them plus whatever the person saved, so the last word is
                // here. Only on the typed list: the headings of the browse list
                // are keyed by position, and dropping a row under them would
                // shift every heading below it.
                rows = CommandBarService.uniqued(searchRows(for: trimmed))
                // A typed query is one ranked list, so it carries no headings
                // of its own. Inside a category it carries exactly one, because
                // a filtered search that looks unfiltered turns "nothing here"
                // into a lie about the whole bar.
                sectionTitles = activeCategory.map { [0: categoryHeading($0, count: rows.count)] }
                    ?? [:]
                isShowingSuggestions = false
            }
            // Typing always lands on the best match; a background load never
            // moves the selection at all.
            //
            // Those are two different refreshes and they were treated as one:
            // keeping the selection by id across a KEYSTROKE meant the row
            // picked at "f" stayed picked all the way through "fire", so the
            // list showed the flame on top and Return opened the browser.
            let queryChanged = trimmed != lastRankedQuery
            lastRankedQuery = trimmed
            if queryChanged {
                selectedIndex = 0
            } else if let keepID = selectedID,
                      let index = rows.firstIndex(where: { $0.id == keepID }) {
                selectedIndex = index
            } else {
                selectedIndex = 0
            }
            selectedID = rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
            setCompactHome(CommandBarHome.isCollapsed(compact: compactMode,
                                                      query: query,
                                                      hasCategory: activeCategory != nil,
                                                      isPeeking: isPeekingHome))
        case .argument, .confirm, .uninstallReview, .uninstallHomebrewConfirm, .actions, .naming,
             .capturingShortcut:
            setCompactHome(false)
        }
        let awaiting = fileSearch.isAwaiting || scriptRunner.isAwaiting
        if awaitsAnswers != awaiting { awaitsAnswers = awaiting }
        refreshPanelLayout()
    }

    /// Only publishes on a real change: this is asked on every keystroke, and
    /// an unchanged value would re-render the whole panel for nothing.
    private func setCompactHome(_ value: Bool) {
        if isCompactHome != value { isCompactHome = value }
    }

    /// The same rows with any repeated id dropped, keeping the first, which is
    /// the better ranked one.
    static func uniqued(_ rows: [CommandBarEntry]) -> [CommandBarEntry] {
        let keep = CommandBarSearch.firstOccurrences(of: rows.map(\.id))
        return keep.count == rows.count ? rows : keep.map { rows[$0] }
    }

    /// Whether some command that takes a number answers to this text, which
    /// is what makes a trailing number an argument instead of search text.
    private func numericCommandMatches(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return catalog.contains { entry in
            entry.numericRange != nil
                && CommandBarSearch.matches(title: entry.title,
                                            keywords: entry.keywords,
                                            query: text)
        }
    }

    private func suggestionRows() -> (rows: [CommandBarEntry], titles: [Int: String]) {
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        let hidden = hiddenCache
        func allowed(_ entry: CommandBarEntry) -> Bool {
            isEnabled(CommandBarPreferences.source(ofRowID: entry.id))
        }
        var rows: [CommandBarEntry] = []
        var titles: [Int: String] = [:]

        // What is selected leads the empty bar: it is the thing the person is
        // already looking at, and the heading shows it so there is no doubt
        // about what the rows underneath would act on.
        if !selectionEntries.isEmpty {
            titles[0] = selectionPreview.isEmpty
                ? bar.selectedTitle
                : bar.selectedTitle + " · " + selectionPreview
            rows.append(contentsOf: selectionEntries)
        }

        let offerable = (catalog + appEntries + macSettingsEntries + windowEntries).filter {
            !hidden.contains($0.stableKey) && allowed($0)
        }
        // On the empty bar there is no ranking to respect, so what the person
        // pinned leads, in the order they pinned it.
        let byKey = Dictionary(offerable.map { ($0.stableKey, $0) },
                               uniquingKeysWith: { first, _ in first })
        let pinnedRows = CommandBarPreferences.leadingPins(pinOrderCache, available: Set(byKey.keys))
            .compactMap { byKey[$0] }
        if !pinnedRows.isEmpty {
            titles[rows.count] = bar.pinnedTitle
            rows.append(contentsOf: pinnedRows)
        }

        let usage = usageCache
        let pinnedIDs = Set(pinnedRows.map(\.id))
        let ids = CommandBarUsage.suggestionIDs(usage: usage,
                                                available: offerable.map(\.id).filter { !pinnedIDs.contains($0) },
                                                curated: CommandBarCatalog.curatedSuggestionIDs,
                                                limit: max(0, 7 - pinnedRows.count))
        let suggestions = ids.compactMap { entriesByID[$0] }
        if !suggestions.isEmpty {
            titles[rows.count] = bar.suggestionsLabel
            rows.append(contentsOf: suggestions)
        }

        // And then everything else, grouped by where it lives. Seven guesses
        // never say how big the app is; this is where someone opening the bar
        // for the first time finds out, by scrolling, with every row runnable.
        // Apps and windows stay out: hundreds of them would bury the commands
        // and they are what search is for.
        var shown = Set(rows.map(\.id))
        var order: [String] = []
        var groups: [String: [CommandBarEntry]] = [:]
        for entry in catalog where !shown.contains(entry.id) && !hidden.contains(entry.stableKey) {
            guard allowed(entry) else { continue }
            shown.insert(entry.id)
            let group = browseGroup(for: entry, bar: bar)
            if groups[group] == nil { order.append(group) }
            // The heading already says it; the row saying it again is noise.
            groups[group, default: []].append(entry.subtitle == group
                                              ? entry.withSubtitle("") : entry)
        }
        for group in order {
            guard let members = groups[group], !members.isEmpty else { continue }
            titles[rows.count] = group
            // Snippets and saved places are made by the person and have no
            // natural end; fifty of one kind would bury every other group
            // below it. Browsing shows a taste of each, and search finds
            // the rest.
            rows.append(contentsOf: members.prefix(Self.browseGroupLimit))
        }

        // What was copied comes last, behind a scroll: it belongs in the bar,
        // but not on screen over whatever the person is doing every time it
        // opens.
        if isEnabled(.clipboard) {
            let copied = CommandBarCatalog.clipboardBrowseEntries(limit: 6, bar: bar) {
                [weak self] entry in
                self?.paste(entry)
            }.filter { !hidden.contains($0.stableKey) && shown.insert($0.id).inserted }
            if !copied.isEmpty {
                titles[rows.count] = bar.kindClipboard
                rows.append(contentsOf: copied)
            }
        }
        return (rows, titles)
    }

    /// The heading a row browses under. Most rows already carry the name of
    /// their area as their caption; the ones whose caption is a live detail
    /// (a battery reading, a folder path) are grouped by what they are.
    private func browseGroup(for entry: CommandBarEntry,
                             bar: CommandBarFeatureStrings) -> String {
        switch CommandBarPreferences.source(ofRowID: entry.id) {
        case .answers: return bar.kindAnswer
        case .links: return bar.kindLink
        case .snippets: return bar.kindSnippet
        case .folders: return bar.kindFolder
        case .actions, .apps, .menus, .windows, .quitApps, .uninstallApps, .settingsPages,
             .macSettings, .clipboard, .emoji, .calculator, .selection, .files, .killProcess:
            return entry.subtitle.isEmpty ? bar.everythingTitle : entry.subtitle
        }
    }

    /// The folded text a row is ranked against. Almost every row answers to
    /// its own title, folded once when the catalog was built. A row that reads
    /// an argument answers to the whole query instead: scored against its name
    /// alone, it would leave the list the moment the argument was typed, which
    /// is exactly when it was about to run.
    private func rankingTitle(for entry: CommandBarEntry,
                              folded: (title: String, keywords: String)?,
                              query: String) -> String {
        guard entry.takesArgument else {
            return folded?.title ?? CommandBarSearch.normalized(entry.matchTitle ?? entry.title)
        }
        // Not cacheable by design: what this row answers to changes with every
        // keystroke. Only the handful of saved searches pay for it.
        return CommandBarSearch.normalized(
            CommandBarLinks.rankingTitle(name: entry.title, query: query))
    }

    private func observeClipboardSearch(_ history: ClipboardHistoryService) {
        guard clipboardHistoryChanges == nil else { return }
        searchedClipboardHistory = history
        // Published entries change before didSet invalidates the result caches.
        // Deliver on the next turn and coalesce changes from the same copy or edit.
        clipboardHistoryChanges = history.$entries.dropFirst().map { _ in () }
            .debounce(for: .milliseconds(15), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.refreshClipboardSearch() }
    }

    private func refreshClipboardSearch() {
        guard searchedClipboardHistory != nil, isVisible, mode == .search, isEnabled(.clipboard),
              activeCategory == nil || activeCategory == .clipboard else { return }
        refreshResults()
    }

    func stopClipboardSearch() {
        clipboardHistoryChanges = nil
        searchedClipboardHistory?.cancelSearch(on: .commandBar)
        searchedClipboardHistory = nil
    }


    private func clipboardRows(matching query: String, bar: CommandBarFeatureStrings,
                               limit: Int = 4) -> [CommandBarEntry] {
        guard isEnabled(.clipboard), AppFeature.clipboardHistory.isAvailable else { return [] }
        observeClipboardSearch(ClipboardHistoryService.shared)
        return CommandBarCatalog.clipboardEntries(matching: query, bar: bar, limit: limit,
            onDeferredResults: { [weak self] in self?.refreshClipboardSearch() },
            paste: { [weak self] in self?.paste($0) })
    }

    private func searchRows(for trimmed: String) -> [CommandBarEntry] {
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        // Inside a category, typing filters that category and nothing else:
        // no answer row, no caps per kind, just the ranking over one list.
        if let category = activeCategory {
            scriptRunner.cancelPending()
            // A search inside one category is not a search for files, so any
            // pending one goes: it would land on a list that has no room for
            // it and refresh the bar for nothing.
            fileSearch.cancelPending()
            let hidden = hiddenCache
            let pool = category == .clipboard
                ? clipboardRows(matching: trimmed, bar: bar, limit: 40)
                // A row the person hid stays hidden here too; the browse path
                // filters it and searching inside the category must agree.
                .filter { !hidden.contains($0.stableKey) }
                : categoryContent(category, bar: bar)
            let now = Date().timeIntervalSince1970
            let habitQuery = pool.contains(where: \.countsUsage)
                ? CommandBarQueryHabits.prepare(trimmed, key: habitKey, cache: &preparedHabitQuery)
                : nil
            let candidates = pool.enumerated().map { index, entry in
                let folded = normalizedByID[entry.id]
                let habitBoost = entry.countsUsage ? habitQuery.map {
                    CommandBarQueryHabits.boost(for: entry.id,
                                                preparedQuery: $0,
                                                store: queryHabitStore.store,
                                                now: now)
                } ?? 0 : 0
                return CommandBarCandidate(index: index,
                                           normalizedTitle: rankingTitle(for: entry, folded: folded,
                                                                         query: trimmed),
                                           normalizedKeywords: folded?.keywords
                                               ?? CommandBarSearch.normalized(entry.keywords),
                                           priority: habitBoost)
            }
            let ranked = CommandBarSearch.rankedIndexes(candidates: candidates, matching: trimmed)
            return ranked.prefix(40).map { pool[$0] }
        }

        // Emoji are a catalog of more than a thousand rows, so they only join
        // a search when the leading colon explicitly asks for them. Selecting
        // the Emoji category takes the path above and remains colon-free.
        if let emojiQuery = CommandBarSearch.emojiQuery(from: trimmed) {
            scriptRunner.cancelPending()
            fileSearch.cancelPending()
            guard isEnabled(.emoji) else { return [] }
            let pool = categoryContent(.emoji, bar: bar)
            guard !emojiQuery.isEmpty else { return Array(pool.prefix(40)) }
            let habitQuery = CommandBarQueryHabits.prepare(
                emojiQuery, key: habitKey, cache: &preparedHabitQuery)
            let now = Date().timeIntervalSince1970
            let candidates = pool.enumerated().map { index, entry in
                let folded = normalizedByID[entry.id]
                let habitPriority = CommandBarQueryHabits.boost(
                    for: entry.id,
                    preparedQuery: habitQuery,
                    store: queryHabitStore.store,
                    now: now)
                return CommandBarCandidate(index: index,
                                           normalizedTitle: folded?.title
                                               ?? CommandBarSearch.normalized(entry.title),
                                           normalizedKeywords: folded?.keywords
                                               ?? CommandBarSearch.normalized(entry.keywords),
                                           priority: habitPriority)
            }
            let ranked = CommandBarSearch.rankedIndexes(candidates: candidates,
                                                         matching: emojiQuery)
            return ranked.prefix(40).map { pool[$0] }
        }

        // A sum is answered, not searched: the result leads and the rest of
        // the list carries on underneath. Its row carries no id prefix of its
        // own, so the switch has to be read here or it would do nothing.
        let answer = CommandBarCatalog.answerEntry(for: trimmed, bar: bar, enabled: isEnabled(.calculator))
        // A web address typed into the bar is opened, not searched: the row
        // leads so Return opens it at once, the way a sum's answer does.
        let openURL = CommandBarCatalog.openURLEntry(for: trimmed, bar: bar)

        // A saved script answers the same way a sum does, once it has run:
        // the row leads, and Return copies what it printed. Same as any
        // other saved link, it stays quiet while the Links source is off or
        // that one link is hidden - a switched-off source must not still
        // spawn a process behind it.
        let savedLinks = CommandBarLinks.decode(
            UserDefaults.standard.data(forKey: DefaultsKey.commandBarLinks))
        let scriptMatch = isEnabled(.links)
            ? CommandBarLinks.matchingScriptLink(in: savedLinks, query: trimmed)
            : nil
        var scriptAnswer: CommandBarEntry?
        if let scriptMatch, !hiddenCache.contains("link.\(scriptMatch.link.id.uuidString)") {
            if let result = scriptRunner.cachedResult(linkID: scriptMatch.link.id,
                                                       argument: scriptMatch.argument) {
                scriptRunner.cancelPending()
                scriptAnswer = CommandBarCatalog.scriptAnswerEntry(link: scriptMatch.link,
                                                                   result: result, bar: bar)
            } else {
                scriptRunner.schedule(link: scriptMatch.link, argument: scriptMatch.argument)
            }
        } else {
            scriptRunner.cancelPending()
        }

        // Files, once the person has named a folder to look in. Asked for
        // rather than waited on: the answer lands a moment later and refreshes
        // the list, the way a saved script's answer does.
        var fileRows: [CommandBarEntry] = []
        if isEnabled(.files), !fileScopeCache.isEmpty {
            if let paths = fileSearch.cachedPaths(for: trimmed) {
                fileSearch.cancelPending()
                fileRows = CommandBarCatalog.fileEntries(paths, bar: bar)
            } else {
                fileSearch.schedule(query: trimmed,
                                    scopes: fileScopeCache,
                                    patterns: fileIgnoreCache)
            }
        } else {
            fileSearch.cancelPending()
        }

        // "brilho 40" is a command with a value; "code 1234" is a search for
        // something copied. The number is only taken off when a command that
        // actually takes one answers to what is left.
        let split = CommandBarSearch.splitTrailingNumber(trimmed)
        let effectiveQuery = split.number != nil && numericCommandMatches(split.text)
            ? split.text
            : trimmed

        let usage = usageCache
        let now = Date().timeIntervalSince1970

        // The clipboard is searched with everything that was typed: digits
        // are part of what people look for.
        let clipboard = clipboardRows(matching: trimmed, bar: bar)

        let names = aliasCache
        let pinnedKeys = pinCache
        let hidden = hiddenCache

        // What is selected comes first, so a tie goes to the thing the person
        // is already looking at.
        var pool = selectionEntries + uninstallSelectionEntries + catalog + appEntries
            + macSettingsEntries + windowEntries
        // Two script names can overlap ("run" and "run report"). Only the
        // longest matching one is eligible; otherwise the shorter row can win
        // a ranking tie and Return runs a different file from the answer shown.
        if let scriptMatch {
            let winnerID = "link.\(scriptMatch.link.id.uuidString)"
            let matchingScriptIDs = Set(
                CommandBarLinks.matchingScriptLinks(in: savedLinks, query: trimmed)
                    .map { "link.\($0.id.uuidString)" })
            pool.removeAll {
                matchingScriptIDs.contains($0.id) && (scriptAnswer != nil || $0.id != winnerID)
            }
        }
        // Quitting an app is a rare, heavy verb: its rows only join the list
        // when the person actually asked to quit something, so they never
        // double the length of an ordinary app search.
        if CommandBarSearch.matchesVerb(trimmed, in: [bar.quitFormat,
                                                      FeatureStrings.commandBar(.enUS).quitFormat]) {
            pool.append(contentsOf: quitEntries)
        }
        // Menu commands are a deep list; below two letters it would bury
        // everything the bar itself can do. Running processes are excluded
        // from ordinary typed search entirely - they only surface once you've
        // explicitly entered the Kill Process category (see categoryContent).
        if effectiveQuery.count >= 2 {
            pool.append(contentsOf: menuEntries)
        }
        pool.append(contentsOf: clipboard)
        pool.append(contentsOf: fileRows)

        // The kind of each surviving row, worked out once: the ranking below
        // needs the same answer and working it out twice would double a walk
        // of the whole pool.
        var sources: [CommandBarSource] = []
        var kept: [CommandBarEntry] = []
        kept.reserveCapacity(pool.count)
        sources.reserveCapacity(pool.count)
        for entry in pool where !hidden.contains(entry.stableKey) {
            let source = CommandBarPreferences.source(ofRowID: entry.id)
            guard isEnabled(source) else { continue }
            kept.append(entry)
            sources.append(source)
        }
        pool = kept

        // Folded once for the whole pass. Every named row and every row this
        // session remembers asks the same question of the same few letters,
        // and folding is four allocations a time.
        let foldedQuery = CommandBarSearch.normalized(effectiveQuery)
        let habitQuery = CommandBarQueryHabits.prepare(
            effectiveQuery, key: habitKey, cache: &preparedHabitQuery)
        let candidates = pool.enumerated().map { index, entry in
            let folded = normalizedByID[entry.id]
            // A name the person gave outranks every title in the catalog:
            // that is the whole point of giving it.
            let aliasBoost = names[entry.stableKey]
                .flatMap { CommandBarPreferences.aliasHit($0, normalizedQuery: foldedQuery)?.rawValue } ?? 0
            let habitPriority = entry.countsUsage
                ? CommandBarQueryHabits.boost(for: entry.id,
                                              preparedQuery: habitQuery,
                                              store: queryHabitStore.store,
                                              now: now)
                : 0
            return CommandBarCandidate(index: index,
                                normalizedTitle: rankingTitle(for: entry, folded: folded,
                                                              query: effectiveQuery),
                                normalizedKeywords: folded?.keywords
                                    ?? CommandBarSearch.normalized(entry.keywords),
                                priority: max(aliasBoost, habitPriority),
                                // A running app is likelier to be the one
                                // wanted, but never enough to beat a better
                                // name match.
                                boost: (entry.countsUsage
                                        ? CommandBarUsage.boost(for: usage[entry.id], now: now)
                                        : 0)
                                    + (entry.isActive ? 20 : 0)
                                    + aliasBoost
                                    // What this session already answered with
                                    // for exactly these letters.
                                    + (entry.countsUsage
                                        ? queryMemory.boost(normalizedQuery: foldedQuery, id: entry.id)
                                        : 0)
                                    // What the Mac itself holds leads what is
                                    // borrowed from the app in front.
                                    + CommandBarPreferences.rankBias(for: sources[index])
                                    // A pin breaks a tie between two equally
                                    // good matches; it never jumps over a
                                    // better one, or the list would go stale.
                                    + (pinnedKeys.contains(entry.stableKey)
                                        ? CommandBarPreferences.pinTieBreak : 0))
        }
        let ranked = CommandBarSearch.featureOrdered(
            CommandBarSearch.rankedIndexes(candidates: candidates, matching: effectiveQuery),
            id: { pool[$0].id }, priority: { candidates[$0].priority })

        // A fact about the Mac only shows when it was asked for by name:
        // "st" must not answer "Storage" over what the person meant.
        let firstToken = foldedQuery.split(separator: " ").first.map(String.init) ?? ""

        // A color typed on its own is placed once the rest of the list is
        // known; a conversion asked for with "to" leads like any answer.
        let colorPreview = answer?.id == "color.preview" ? answer : nil
        var counts: [String: Int] = [:]
        var result: [CommandBarEntry] = []
        if let answer, colorPreview == nil { result.append(answer) }
        if let openURL { result.append(openURL) }
        if let scriptAnswer { result.append(scriptAnswer) }
        for index in ranked {
            let entry = pool[index]
            if entry.id.hasPrefix("answer."), !entry.matchesAnswerName(firstToken) {
                continue
            }
            if let kind = Self.kindLimits.first(where: { entry.id.hasPrefix($0.prefix) }) {
                let used = counts[kind.prefix, default: 0]
                guard used < kind.limit else { continue }
                counts[kind.prefix] = used + 1
            }
            result.append(entry)
            if result.count >= 12 { break }
        }
        if let colorPreview {
            result.insert(colorPreview, at: CommandBarSearch.colorPreviewIndex(
                rowTitles: result.map(\.title), query: trimmed))
            if result.count > 12 { result.removeLast() }
        }
        return result
    }
}
