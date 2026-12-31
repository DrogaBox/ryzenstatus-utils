// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// The command bar: one floating field, summoned by a global shortcut, that
/// finds and runs everything the app can do. The panel never activates, so
/// the app the person was using keeps focus the whole time; actions that type
/// or paste land exactly where the caret already is. Closed, it keeps one
/// prepared panel, with no polling or observers.
final class CommandBarService: ObservableObject {
    static let shared = CommandBarService()

    /// What the field is asking for right now. Argument mode asks for the
    /// number of a command like "brilho"; confirm guards a destructive one.
    enum Mode: Equatable {
        case search
        case argument(entryID: String)
        case confirm(entryID: String)
        /// The full leftover-files checklist for one app, in place of a
        /// one-line confirm: this is what `uninstallAppURL` rows lead to.
        case uninstallReview(entryID: String)
        /// Guards a Homebrew-managed app's removal, since that runs `brew
        /// uninstall` and takes longer than a Trash move - the same extra
        /// step the Settings page and menu panel already ask for.
        case uninstallHomebrewConfirm(entryID: String)
        /// The list of things that can be done to one row: pin it, name it,
        /// hide it, forget it. Everything the person controls lives here, one
        /// key away from whatever they were looking at.
        case actions(entryID: String)
        case naming(entryID: String)
        /// Waiting for the person to press the combination they want for one
        /// row. Every other key is theirs while this lasts.
        case capturingShortcut(entryID: String)

        var isUninstallFlow: Bool {
            switch self {
            case .uninstallReview, .uninstallHomebrewConfirm: return true
            default: return false
            }
        }

        /// A Return still held from the press that opened a question must not
        /// answer it: Restart and Shut Down close every app.
        func ignoresRepeatedReturn(_ keyCode: Int, isRepeat: Bool) -> Bool {
            guard isRepeat, keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter else { return false }
            if case .confirm = self { return true }
            return isUninstallFlow
        }
    }

    /// One line in the actions list.
    struct RowAction: Identifiable {
        let id: String
        let title: String
        let symbolName: String
        let isDestructive: Bool
        let run: () -> Void

        init(id: String,
             title: String,
             symbolName: String,
             isDestructive: Bool = false,
             run: @escaping () -> Void) {
            self.id = id
            self.title = title
            self.symbolName = symbolName
            self.isDestructive = isDestructive
            self.run = run
        }
    }

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            stopClipboardSearch()
            uninstallWarning = nil
            uninstallFinderRequestID = nil
            if mode.isUninstallFlow {
                AppUninstaller.shared.reset()
                mode = .search
            }
            // The argument field is temporary. Keep the completed search and
            // its original spelling intact until returning to search mode.
            if case .argument = mode {
                refreshResults()
                return
            }
            queryBeforeCompletion = CommandBarCompletion.retainedOriginal(
                queryBeforeCompletion,
                completedValue: completedQuery,
                afterChangingTo: query)
            if queryBeforeCompletion == nil { completedQuery = nil }
            refreshResults()
        }
    }

    @Published var uninstallWarning: String?
    @Published var rows: [CommandBarEntry] = []
    @Published var isShowingSuggestions = false
    /// The heading that belongs above a row, by its position. What was pinned
    /// deserves to be seen as pinned, and what is selected deserves to be seen
    /// as the thing being acted on, instead of both being mixed into a list of
    /// guesses.
    @Published var sectionTitles: [Int: String] = [:]
    /// One line of whatever is selected, for the heading to show what the rows
    /// above the list are about to act on.
    @Published var selectionPreview = ""
    @Published var selectedIndex = 0
    /// How many columns the emoji grid is showing. The view measures the real
    /// layout and reports it here; the arrow keys read it to walk a row instead
    /// of a list. Zero outside the grid, where arrows mean what they always did.
    @Published var emojiGridColumns = 0
    @Published var mode: Mode = .search
    @Published var presentationID = UUID()
    @Published var shortcutRegistrationFailed = false
    /// Whether the emoji key's own registration was refused, because another
    /// app got to the combination first. Shown in Settings so the key is not
    /// a mystery.
    @Published var emojiShortcutRegistrationFailed = false
    /// Set when a sync switched the emoji key off because macOS answers its
    /// combination and the take-over was never agreed. Settings says why.
    @Published var emojiShortcutSwitchedOff = false
    /// Rows whose own combination the system refused, because another app got
    /// there first. Shown in Settings so the key is not a mystery.
    @Published var refusedRowShortcutKeys: Set<String> = []
    /// The one kind of result the list is narrowed to, or nil for everything.
    /// This is the drill-in the launchers people know: one tap on Apps and the
    /// bar becomes a list of every app, still searchable, still one Esc from
    /// home.
    @Published var activeCategory: CommandBarSource?
    /// The categories worth offering right now, in a fixed order, only the
    /// ones with something in them.
    @Published var categoryChips: [CommandBarSource] = []

    /// True while Command is held down. The bar can already run the first nine
    /// rows with ⌘1…⌘9, but nothing ever said so; holding the key now shows the
    /// numbers, which teaches it without a single pixel of permanent clutter.
    @Published var commandIsHeld = false

    /// True when the bar was dragged off the spot it opens on by default,
    /// so Settings can offer the way back.
    @Published var hasCustomPosition = false

    /// True while the bar is the field alone: compact mode, nothing typed,
    /// no category open. The panel drops its divider and footer while this
    /// is set.
    @Published var isCompactHome = false

    /// Where the open bar shows: its own window, a window the Dynamic Island
    /// drops below itself, or inside the open island.
    @Published var presentation = CommandBarPresentation.window

    /// True while a file search or a saved script is still answering what
    /// was typed. The companion thinks meanwhile.
    @Published var awaitsAnswers = false

    /// The companion's face as the bar goes back into the island: a wink
    /// goodbye, or determined once something ran.
    var farewell = NotchMascotMood.wink

    let menusHotkey = QuickToolHotkey(id: 190)
    @Published var menusShortcutRegistrationFailed = false
    let hotkey = QuickToolHotkey(id: 20)
    /// The emoji grid's own key. Unlike the bar's field key this one never
    /// opens the field: it lands on the tiles, and takes the combination over
    /// from the system emoji picker when the person accepts the offer.
    /// Id 11 sits outside the 25+ range the capture tools count up from —
    /// the shared handler routes by id, so a shared id would let the
    /// capture tools' sync drop this hotkey out of its route.
    let emojiHotkey = QuickToolHotkey(id: 11)
    var rowHotkeys: [String: QuickToolHotkey] = [:]
    var panel: NSPanel?
    var keyMonitor: Any?
    /// The keyUp twin of `keyMonitor`, for the fallback drain's debts.
    var keyUpMonitor: Any?
    var outsideClickMonitor: Any?
    var localClickMonitor: Any?
    var flagsMonitor: Any?
    var activationObserver: NSObjectProtocol?

    var catalog: [CommandBarEntry] = [] { didSet { foldedSections[.catalog] = nil } }
    let scriptRunner = CommandBarScriptRunner()
    let fileSearch = CommandBarFileSearch()
    /// Which row answered which few letters, for as long as the app runs. Not
    /// stored: the bar forgets everything typed into it when it goes.
    var queryMemory = CommandBarQueryMemory()
    /// Counts choices, so the memory can order its own entries without a clock.
    var queryMemoryStep = 0
    var entriesByID: [String: CommandBarEntry] = [:]
    var normalizedByID: [String: (title: String, keywords: String)] = [:]
    var entriesByStableKey: [String: CommandBarEntry] = [:]
    var presentationLifecycle = CommandBarPresentationLifecycle()
    var deferredRowShortcut = CommandBarDeferredRowShortcut()
    /// The emoji key's warning state across syncs, so a reason Settings is
    /// showing is not erased by the sync that the toggle's own change causes.
    var emojiShortcutState = CommandBarEmojiShortcutState()
    @Published var appEntries: [CommandBarEntry] = [] {
        didSet { foldedSections[.apps] = nil }
    }
    var windowEntries: [CommandBarEntry] = [] { didSet { foldedSections[.windows] = nil } }
    var quitEntries: [CommandBarEntry] = [] { didSet { foldedSections[.quit] = nil } }
    var uninstallEntries: [CommandBarEntry] = [] { didSet { foldedSections[.uninstallApps] = nil } }
    var uninstallableAppIDs: Set<String> = []
    /// The raw scan is what gets cached; the rows are rebuilt on every open so
    /// the live dot and the running apps are never a stale picture.
    var cachedApps: [InstalledApps.InstalledApp] = []
    /// The opening whose answers are waiting on the coalesced rebuild.
    var pendingAnswerRefresh: UUID?
    @Published var appsLoading = false
    var pendingAppShortcut = CommandBarRowShortcuts.PendingAppLaunch()
    var windowsLoading = false
    var windowsLoadedAt: Date?
    var menuEntries: [CommandBarEntry] = [] { didSet { foldedSections[.menus] = nil } }
    var emojiEntries: [CommandBarEntry] = [] {
        didSet {
            foldedSections[.emoji] = nil
            emojiBaseFold = nil
        }
    }
    /// The emoji rows' folded text without aliases. Unlike every other
    /// folded copy it survives the panel closing: it is the same fixed list
    /// for everyone, nothing typed or seen, and refolding it was most of the
    /// first index on every opening.
    var emojiBaseFold: [(title: String, keywords: String)]?
    /// The Mac's own Settings panes, scanned once per launch. The language
    /// they were built in comes with them, because the words they answer to
    /// are translated and a change of language has to reread them.
    var macSettingsEntries: [CommandBarEntry] = [] { didSet { foldedSections[.macSettings] = nil } }
    var macSettingsLanguage: AppLanguage?
    var macSettingsLoading = false
    /// Rows that act on what was selected when the bar opened. Read once per
    /// opening and thrown away on close: a selection is a moment, not a state.
    var selectionEntries: [CommandBarEntry] = [] { didSet { foldedSections[.selection] = nil } }
    var selectionLoading = false
    /// One row per running process. Read once per opening through
    /// `KillProcessService`'s own cache, same lifetime as `selectionEntries`.
    var killProcessEntries: [CommandBarEntry] = [] { didSet { foldedSections[.killProcess] = nil } }
    var killProcessEntriesLoading = false
    /// One row for whatever single app is selected in Finder's Applications
    /// folder, same lifetime as `selectionEntries`.
    var uninstallSelectionEntries: [CommandBarEntry] = [] { didSet { foldedSections[.uninstallSelection] = nil } }
    var uninstallSelectionLoading = false
    var uninstallFinderRequestID: UUID?
    var pendingHomebrewRemoval: AppUninstaller.HomebrewRemovalConfirmation?
    /// True while the bar is closing, so nothing is rebuilt on the way out.
    var isTearingDown = false
    var menusLoading = false
    var menusLoadedAt: Date?
    var menuOwnerPID: pid_t?
    /// The language the rows were built in, so a change of language while the
    /// bar is open rebuilds them instead of mixing two languages in one list.
    var builtLanguage: AppLanguage?
    /// Cached off the main thread on show(): the Apple Event status check
    /// blocks, and the Trash row wants to be honest about a denied consent.
    var finderAutomationDenied = false
    /// The query to restore when Esc leaves argument or confirm mode.
    var savedQuery = ""
    /// Tab replaces the field with a title, but the search that found that
    /// title is what app-choice learning should remember.
    var queryBeforeCompletion: String?
    var completedQuery: String?
    /// The last thing typed, kept only in memory so reopening can offer it.
    var lastQuery = ""
    /// Where the pointer sat when the bar opened. A row under a pointer that
    /// has not moved must not steal the selection from the keyboard.
    var lastPointerLocation = NSPoint.zero
    var panelScreen: NSRect?
    /// The island's panel while the bar is open inside it.
    weak var islandHost: NSPanel?
    /// Where the drop leaves the island, read as the bar takes the keyboard.
    var dropSource: CGRect?
    /// Keys typed before the field was drawn, kept in order for it.
    var pendingKeys: [NSEvent] = []
    /// The selected row's id, so a rebuilt list keeps the selection on the
    /// same command instead of on the same position.
    var selectedID: String?
    /// What the ranking last ran on, to tell a keystroke apart from a list
    /// rebuilt underneath by a background load.
    var lastRankedQuery: String?
    /// Decoded once when preferences reload, never while a keystroke ranks
    /// rows. The second cache keeps already-keyed prefixes for this opening.
    var queryHabitStore = CommandBarQueryHabitStoreCache()
    var preparedHabitQuery = CommandBarQueryHabits.PreparationCache()
    let habitKey = CommandBarLearning.installationKey()
    /// The system only shows its Accessibility prompt once; after that a
    /// refusal is a beep, the pattern the other quick tools follow.
    var promptedForAccessibility = false
    var restartObserver: NSKeyValueObservation?
    var restartApp: NSRunningApplication?
    var restartURL: URL?

    private init() {
        queryHabitStore.reload(UserDefaults.standard.string(forKey: DefaultsKey.commandBarQueryHabits))
        menusHotkey.onPress = { [weak self] in
            self?.show(promptingFor: nil, category: .menus)
        }
        hotkey.onPress = { [weak self] in self?.toggle() }
        emojiHotkey.onPress = { [weak self] in self?.toggleEmoji() }
        scriptRunner.onResult = { [weak self] in self?.refreshResults() }
        fileSearch.onResult = { [weak self] in self?.refreshResults() }
    }

    /// What was in the field, and what was selected, at the instant a row ran.
    /// Closing the bar wipes both before the row's own closure gets to work,
    /// so they are handed over here instead of being read back from a panel
    /// that is already gone.
    var queryWhenRun = ""
    var selectionWhenRun = ""

    /// The text the person had selected when the bar opened, for the rows and
    /// the saved destinations that act on it.
    var selectedText = ""

    /// The chip order. Fixed, so the row never reshuffles under a pointer.
    static let chipOrder: [CommandBarSource] = [
        .actions, .apps, .clipboard, .windows, .menus, .settingsPages, .macSettings,
        .snippets, .emoji, .folders, .links,
    ]

    /// What the person pinned and what they bound, kept in memory. Both are
    /// asked once per row on every single render of the list, and reading them
    /// from disk there means parsing the same JSON ninety times for one frame.
    var pinCache: Set<String> = []
    var pinOrderCache: [String] = []
    var shortcutCache: [String: GlobalShortcut] = [:]
    /// The rest of what the person decided, cached for the same reason and
    /// with the same lifetime: read once when the bar opens, asked for by
    /// every row on every keystroke after that.
    var aliasCache: [String: String] = [:] {
        didSet { if aliasCache != oldValue { foldedSections = [:] } }
    }
    var hiddenCache: Set<String> = []
    var disabledCache: Set<CommandBarSource> = []
    var usageCache: [String: CommandBarUse] = [:]
    /// Cached like the pins: read once per open, checked on every keystroke.
    var compactMode = false
    /// The list was asked for anyway, through `peekHome()`. Cleared on the
    /// next open.
    var isPeekingHome = false
    /// The folders a file search looks in, already resolved, and the names it
    /// never shows. Resolving reads the home folder, which is far too much to
    /// do on a keystroke and never changes between two of them.
    var fileScopeCache: [String] = []
    var fileIgnoreCache: [String] = []
    var fileSearchPreferenceSignature: String?
    var fileScopeLoadGeneration = 0
    var builtEmojiInputs: EmojiInputs?
    var micMuteChanges: AnyCancellable?

    /// Each list's folded copy, dropped by the `didSet` when that list is
    /// assigned again. The lists land from separate background passes, each
    /// calling `indexEntries()`, so one opening indexes seven to ten times.
    var foldedSections: [PoolSection: [(title: String, keywords: String)]] = [:]

    /// How many rows one group may show while browsing.
    static let browseGroupLimit = 12

    /// How many rows each kind may contribute, so one provider never floods
    /// the list. Actions have no cap: they are what the bar is for.
    static let kindLimits: [(prefix: String, limit: Int)] = [
        ("app.", 5), ("window.", 4), ("quit.", 3), ("menu.", 5), ("emoji.", 6),
        ("settings.", 4), ("macsettings.", 4), ("clipboard.", 4), ("snippet.", 4),
        ("file.", 4),
        // Every switch answers to the same verb, so searching that verb would
        // otherwise fill the list with twenty rows that all read alike.
        ("toggle.", 5),
    ]

    weak var searchedClipboardHistory: ClipboardHistoryService?
    var clipboardHistoryChanges: AnyCancellable?

    @Published var actionIndex = 0
    /// Set when the name being typed already belongs to another row.
    @Published var aliasWarning: String?
    /// Whether the recording tap could exist. When it could not (no
    /// Accessibility), the panel's monitors own the captured key's held-key
    /// drain through `fallbackRouter`.
    var recordingTapAvailable = true
    var fallbackRouter = CommandBarRowShortcuts.FallbackKeyRouter()

    static let spotlightPaths = CommandBarSpotlightPaths()
}
