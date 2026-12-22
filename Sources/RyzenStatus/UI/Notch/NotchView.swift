// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

struct NotchView: View {
    @ObservedObject var service: NotchService
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var music = NowPlayingService.shared
    @ObservedObject private var launcher = QuickLauncherService.shared
    @ObservedObject private var updates = UpdateService.shared
    @AppStorage(DefaultsKey.notchLiquidGlassEnabled) private var glass = false
    @AppStorage(DefaultsKey.notchLevelBelow) private var levelBelow = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var headerHovered = false
    private var text: NotchStrings { FeatureStrings.notch(l10n.language) }

    var body: some View {
        surface
            // An activity arriving over the resting companion fades in as the
            // companion fades out, and one ending fades back into it, instead
            // of cutting from one to the other in a frame. A song leaving has its
            // own departure. A companion that stays to react is drawn over the
            // new strip where it stood, so the swap under it is left
            // unanimated: two of it crossfading in one place would dim it.
            .transaction(value: service.compactActivity) { transaction in
                guard !reduceMotion, !service.mascotLingers else { return }
                let arrives = service.compactActivity != nil && service.mascotJustRested
                let leaves = service.compactActivity == nil && service.mascotAtRest
                    && service.departingMusic == nil && service.lingeringMusic == nil
                guard arrives || leaves else { return }
                transaction.animation = .easeInOut(duration: NotchMascotMotion.restCrossfade)
            }
            .frame(width: service.surfaceSize.width, height: service.surfaceSize.height, alignment: .top)
            .foregroundStyle(.white)
            // The window server leaves SwiftUI content that ignores hit tests
            // out of its own hit test unless it is fully opaque. The backdrop
            // ignores them (allowsHitTesting(false) in NotchSurfaceBackground),
            // and open glass has no opaque black beneath it, so a click or a
            // wheel over empty glass would reach the window behind: the page
            // stops scrolling between cards and the island loses focus. A fill
            // too faint to see takes hit tests and keeps the surface in this
            // window, as the opaque black of a black island does.
            .background(shape.offset(x: service.surfaceShift).fill(Color.black.opacity(0.01)))
            .contentShape(shape.offset(x: service.surfaceShift))
            // The backdrop is a separate, non-interactive hosting view. Claim
            // empty space here so SwiftUI keeps the taps that land on it. This
            // draws nothing, so it does not hold a click in this window at the
            // window server; the fill above does.
            .onTapGesture { }
            .onChange(of: reduceTransparency) {
                DispatchQueue.main.async { service.refreshPresentation(animated: false) }
            }
            .onChange(of: contrast) {
                DispatchQueue.main.async { service.refreshPresentation(animated: false) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.colorScheme, .dark)
            .environment(\.notchPresentation, true)
            .environment(\.notchGlassSurface, usesGlassSurface)
            .tint(.white)
            .accessibilityIdentifier("notch.surface")
    }

    private var usesGlassSurface: Bool {
#if compiler(>=6.2)
        if #available(macOS 26, *), glass, !reduceTransparency {
            // Resting wings, compact activities and small status notices keep
            // blending into the physical camera cutout.
            return service.usesGlassSurface
        }
#endif
        return false
    }

    private var shape: NotchShape {
        NotchShape.island(height: service.surfaceSize.height, geometry: service.geometry)
    }

    @ViewBuilder private var surface: some View {
        if service.fullscreenCompact {
            Color.clear.accessibilityHidden(true)
        } else if let options = service.captureControls {
            if service.captureControlsCollapsed, floats {
                NotchCapsuleCaptureStrip(symbol: options.selectedTool.systemImageName, geometry: service.geometry,
                                         size: service.surfaceSize)
            } else if service.captureControlsCollapsed {
                HStack(spacing: 0) {
                    Image(systemName: options.selectedTool.systemImageName).frame(width: 28)
                    Color.clear.frame(width: service.geometry.cameraWidth)
                    Image(systemName: "chevron.down").frame(width: 28)
                }
                .font(.system(size: 10, weight: .semibold))
                .frame(maxHeight: .infinity)
                .accessibilityHidden(true)
            } else {
                NotchCaptureControlsView(options: options, service: service, layout: service.captureControlsLayout)
            }
        } else if service.expanded {
            if service.showingCommandBar {
                commandBarPage
            } else {
                expanded
                    // The companion beside the camera watches the pointer go
                    // over the island.
                    .onContinuousHover { phase in
                        guard service.mascotResidentShows else { return }
                        switch phase {
                        case .active: NotificationCenter.default.post(name: .notchMascotPointerMoved, object: nil)
                        case .ended: NotificationCenter.default.post(name: .notchMascotPointerLeft, object: nil)
                        }
                    }
                    .overlay(alignment: .top) { residentMascot }
                    .overlay(alignment: .top) { pocketCard }
            }
        } else if service.dragPlaceholder {
            Group {
                if service.mascotOn {
                    // The companion stands by the hint and watches the file come.
                    HStack(spacing: 8) {
                        NotchMascotView(look: NotchMascotSupport.look(), size: 20, followsDrag: true, facesOnly: true)
                            .frame(width: 20, height: 20)
                            .accessibilityHidden(true)
                        Text(text.dropHint)
                    }
                } else {
                    Label(text.dropHint, systemImage: "tray.and.arrow.down")
                }
            }
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.24),
                                      style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 18)
                .padding(.top, service.geometry.safeContentTop)
        } else if let notice = service.stripNotice {
            if service.noticeExpanded, let content = notice.notification {
                NotchNotificationPreviewView(notice: notice, content: content, service: service)
                    .padding(.horizontal, NotchLayout.horizontalInset)
                    .padding(.top, service.geometry.safeContentTop)
                    .padding(.bottom, NotchLayout.bottomInset)
                    .frame(width: service.surfaceSize.width, height: service.surfaceSize.height, alignment: .top)
                    .id(notice.clickTarget)
            } else {
                Button {
                    service.activateNotice(notice)
                } label: {
                    Group {
                        if floats {
                            // A departing notice keeps its own row while the capsule closes.
                            NotchCapsuleNoticeView(notice: notice, geometry: service.geometry,
                                                   size: service.notice == nil ? service.capsuleNoticeSurface(notice)
                                                       : service.surfaceSize)
                        } else {
                            NotchNoticeView(notice: notice, geometry: service.geometry, hidesMascot: service.mascotBridging)
                        }
                    }
                    // Beside a camera the notice reaches further toward its
                    // wider side, and takes clicks all the way to its end.
                    .contentShape(Rectangle().offset(x: floats ? 0
                        : service.geometry.noticeShift(notice.wings(in: service.geometry))))
                }
                // A floating capsule lights up under the pointer. Beside a
                // camera the wash would outline the housing, so the notch keeps
                // its notices plain, as its other strips are.
                .buttonStyle(NotchButtonStyle(cornerRadius: 14, lifts: false, highlights: floats))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(notice.accessibilityText)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { service.activateNotice(notice) }
                .accessibilityHint(text.open)
                .id(notice.clickTarget)
                .transition(.opacity)
            }
        } else if service.peeking {
            HStack {
                navigation
                Spacer(minLength: 8)
                NotchIconButton(symbol: "chevron.down", title: text.open) { service.open() }
            }
            .padding(.horizontal, NotchLayout.horizontalInset).padding(.top, service.geometry.safeContentTop)
        } else if let activity = service.compactActivity {
            if service.showsCompactActivityPicker {
                let layout = service.compactActivityPickerLayout
                VStack(spacing: 0) {
                    let strip = service.compactStripSize(for: activity, companion: service.compactCompanion)
                    ZStack(alignment: .top) {
                        activityStrip(activity, size: strip)
                            .frame(width: strip.width, height: layout.headerHeight, alignment: .top)
                            .id(NotchPickedStrip(activity: activity, companion: service.compactCompanion))
                            .transition(.blurReplace)
                    }
                    .frame(height: layout.headerHeight, alignment: .top)
                    NotchActivityPicker(activities: service.compactActivities, selected: activity,
                                        combinations: service.compactActivityCombinations,
                                        combination: service.compactCompanion.map {
                                            NotchActivityCombination(primary: activity, companion: $0)
                                        },
                                        columns: layout.columns, language: l10n.language,
                                        select: service.selectCompactActivity, combine: service.selectCompactCombination)
                        .padding(.horizontal, NotchActivityPickerLayout.horizontalInset)
                        .padding(.vertical, NotchActivityPickerLayout.verticalInset)
                }
            } else {
                // Hover grows the capsule around its strip, as it grows the
                // notch around its wings. Drawn at the grown size, a song's
                // cover and bars jumped out at once while the shape still grew.
                let strip = service.compactStripSize(for: activity, companion: service.compactCompanion)
                activityStrip(activity, size: strip)
                    .modifier(NotchMascotActivityVisit(service: service,
                                                       track: service.mascotTrack(overActivityStrip: strip),
                                                       ownStrip: true))
                    .transition(companionSwap)
            }
        } else if let departingMusic = service.departingMusic ?? service.lingeringMusic {
            Group {
                if floats { NotchCapsuleMusicStrip(service: service, snapshot: departingMusic) }
                else { NotchMusicStrip(service: service, snapshot: departingMusic) }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else if floats {
            NotchCapsuleRestingView(service: service, size: service.surfaceSize)
                .transition(companionSwap)
        } else {
            compact
                .transition(companionSwap)
        }
    }

    /// The island floats as a capsule, whose strips run end to end.
    private var floats: Bool { service.geometry.floats }

    /// A strip and the companion at rest swap through black, where a
    /// crossfade would show it half faded over the strip's text.
    private var companionSwap: AnyTransition { service.mascotAtRest ? .notchFadeThrough : .opacity }

    /// `size` is the capsule's; a hanging strip keeps the camera's geometry.
    @ViewBuilder private func activityStrip(_ activity: NotchCompactActivity, size: CGSize) -> some View {
        if floats {
            switch activity {
            case .timer: NotchCapsuleTimerStrip(service: service, size: size)
            case .watch: NotchCapsuleWatchStrip(service: service, size: size)
            case .downloads: NotchCapsuleDownloadStrip(service: service, size: size)
            case .agents: NotchCapsuleAgentStrip(service: service, size: size)
            case .calendar: NotchCapsuleCalendarStrip(service: service, size: size)
            case .music: NotchCapsuleMusicStrip(service: service, size: size, interactive: true)
            case .keepAwake: NotchCapsuleKeepAwakeStrip(service: service, size: size)
            }
        } else {
            // Handed down, the wings stay as they were drawn while a strip
            // whose activity just ended leaves, instead of following the
            // service to an island with no activity, where they are empty.
            let geometry = service.compactActivityGeometry
            switch activity {
            case .timer: NotchTimerStrip(service: service, displayGeometry: geometry)
            case .watch: NotchWatchStrip(service: service, displayGeometry: geometry)
            case .downloads: NotchDownloadStrip(service: service, displayGeometry: geometry)
            case .agents: NotchAgentStrip(service: service, displayGeometry: geometry)
            case .calendar: NotchCalendarStrip(service: service, displayGeometry: geometry)
            case .music: NotchMusicStrip(service: service, displayGeometry: geometry, interactive: true)
            case .keepAwake: NotchKeepAwakeStrip(service: service, displayGeometry: geometry)
            }
        }
    }

    private var compact: some View { NotchRestingStrip(service: service) }

    /// Open beside a camera, the companion stays where it rested closed, and
    /// plays there what happens while the island is open.
    @ViewBuilder private var residentMascot: some View {
        if service.mascotResidentShows {
            let track = service.mascotResidentTrack(surfaceWidth: service.expandedSize.width)
            // Moved to the camera's other side, it crosses behind the camera here too.
            NotchMascotTrackView(look: NotchMascotSupport.look(), track: track, rests: true,
                                 visit: service.mascotVisit.flatMap { $0.kind == .cross ? $0 : nil },
                                 mood: service.mascotRestingMood, reaction: service.mascotReaction, followsIsland: true)
                .frame(width: track.width, height: track.height)
                // The window's own layer shows it while the island opens around it.
                .opacity(service.mascotBridging ? 0 : 1)
                .animation(nil, value: service.mascotBridging)
                .allowsHitTesting(false)
                .transition(.opacity)
                // A click on it opens the Pocket Card.
                .overlay(alignment: .topLeading) {
                    Color.clear
                        .frame(width: track.size * 1.3, height: track.size * 1.3)
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation(.snappy) { service.mascotPocketCardShown.toggle() } }
                        .offset(x: track.rest - track.size * 0.65, y: track.baseline - track.size * 0.65)
                        .accessibilityLabel(FeatureStrings.notchMascotRPG(L10n.shared.language).text(.pocketCard))
                        .accessibilityAddTraits(.isButton)
                }
        }
    }

    /// The companion's arcade card, below the strip on its side of the camera.
    @ViewBuilder private var pocketCard: some View {
        if service.mascotPocketCardShown, service.mascotResidentShows {
            NotchMascotPocketCard(service: service)
                .padding(.top, service.geometry.stripHeight + 6)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: service.mascotSide == .left ? .leading : .trailing)
                .transition(.scale(scale: 0.92, anchor: .top).combined(with: .opacity))
        }
    }

    /// The Command Bar in the open island: its field below the camera, its
    /// list below the field, and the island as tall as the two.
    private var commandBarPage: some View {
        CommandBarView(presentation: .island)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { service.updateCommandBarHeight($0) }
            .padding(.top, service.geometry.safeContentTop)
            .frame(width: service.surfaceSize.width, height: service.surfaceSize.height, alignment: .top)
    }

    private var showsDetail: Bool { service.showingAppPanel || service.selectedMetric != nil }

    private var expanded: some View {
        VStack(spacing: NotchLayout.spacing) {
            header.zIndex(1)
            Group {
                if service.showingSections {
                    NotchSectionsView(service: service)
                } else if scrollsVertically {
                    ScrollView {
                        content
                            .frame(height: contentOverflows ? pageSize.height : nil)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding(.bottom, 4)
                            .contentShape(Rectangle())
                    }
                    .scrollIndicators(.automatic)
                    .notchScrollEdgeFade()
                } else {
                    content
                }
            }
            .frame(width: service.contentSize.width, height: service.contentSize.height, alignment: .top)
            .clipShape(NotchPageClip(top: service.expandedGeometry.headerTopInset
                                        + service.expandedGeometry.headerRowHeight + NotchLayout.spacing))
        }
        .padding(.horizontal, NotchLayout.horizontalInset)
        .padding(.top, service.expandedGeometry.headerTopInset)
        .padding(.bottom, NotchLayout.bottomInset)
        .frame(width: service.expandedSize.width, height: service.expandedSize.height, alignment: .top)
        // The island grows by the row while the reading shows there.
        .overlay(alignment: .bottom) {
            if let feedback = bottomFeedback {
                NotchExpandedLevelView(notice: feedback)
                    .padding(.horizontal, 10)
                    .frame(width: 170, height: 28)
                    .background(.black, in: Capsule())
                    .padding(.bottom, NotchLayout.bottomInset)
            }
        }
        .onChange(of: bottomFeedback != nil, initial: true) { _, shows in service.setLevelRowVisible(shows) }
        // Opening the island makes its panel key, so Keyboard navigation would ring
        // the first header button. Show the ring once keyboard input begins.
        .focusEffectDisabled(!service.showsKeyboardFocus)
        // The island's own actions sit in its secondary-click menu, with no
        // button of their own in the row; VoiceOver lists them here.
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: service.pinned ? text.unpin : text.pin) { service.pinned.toggle() }
        .accessibilityAction(named: l10n.s.menuSettings) { service.openSettings() }
        .accessibilityAction(named: text.collapse) { service.collapse() }
    }

    /// Keep each page's minimum usable layout reachable when a custom height
    /// or the display leaves less room. The outer silhouette stays unchanged.
    private var pageSize: CGSize {
        var size = service.contentSize
        guard !showsDetail else { return size }
        switch service.selected {
        case .controls:
            let items = NotchSupport.controls()
            let shortcuts = items.filter { $0 != .music && !$0.isLevel }
            size.height = max(size.height, NotchLayout.controls(
                hasCards: items.contains(.music) || items.contains(where: \.isLevel),
                shortcutCount: shortcuts.count, width: size.width, height: size.height).height)
        case .timer:
            let session = NotchTimerService.shared.session
            size.height = max(size.height, NotchLayout.timer(
                mode: session.hasSession ? session.mode : NotchTimerSupport.savedMode(),
                hasSession: session.hasSession, width: size.width, height: size.height))
        case .calendar:
            size.height = max(size.height, NotchLayout.calendarMonthMinimumHeight)
        case .clipboard:
            // Search, spacing and a complete card with its action row.
            size.height = max(size.height, NotchLayout.clipboardSearchHeight + NotchLayout.rowSpacing
                              + NotchLayout.clipboardCardHeight)
        case .camera:
            // Keep permission and error messages, and the stop button, reachable.
            size.height = max(size.height, 144)
        case .mixer:
            // Shorten the tracks before pushing mute and level controls offscreen.
            size.height = max(size.height, 144)
        case .music:
            let controlsRow = AppFeature.mixer.isAvailable || NotchLyricsSupport.isEnabled() || NotchQueueSupport.isEnabled()
                ? NotchLayout.musicControlsRowHeight + NotchLayout.rowSpacing : 0
            let player = music.playback == nil ? NotchLayout.musicIdleHeight
                : NotchLayout.musicPlayerHeight(layout: service.geometry.layout, height: size.height)
            size.height = max(size.height, player + controlsRow)
        case .files:
            // One shelf tile, its vertical insets, the footer and their gap.
            size.height = max(size.height, 88 + 8 + 28 + NotchLayout.rowSpacing)
        default: break
        }
        return size
    }

    private var contentOverflows: Bool { pageSize.height > service.contentSize.height }

    private var scrollsVertically: Bool {
        guard !service.showingAppPanel else { return false }
        return contentOverflows || service.selectedMetric != nil
            || (service.selected == .captures && service.captureContent != nil)
            || (service.selected == .tools && launcher.isEditing && launcher.activeUtility == nil)
    }

    private var headerFeedback: NotchNotice? {
        guard let notice = service.notice, notice.level != nil,
              [.volume, .brightness, .keyboardLight].contains(notice.event) else { return nil }
        return notice
    }

    /// With the option on, a reading takes a row of its own below the page
    /// when the island can grow by it; otherwise it covers the top row's
    /// leading side for the moment it shows.
    private var readsLevelBelow: Bool {
        headerFeedback != nil && levelBelow && !service.choosingFileDropDestination
            && service.levelRowFits(pageHeight: service.pageExpandedSize.height)
    }
    private var topFeedback: NotchNotice? { readsLevelBelow ? nil : headerFeedback }
    private var bottomFeedback: NotchNotice? { readsLevelBelow ? headerFeedback : nil }

    private var header: some View {
        HStack(spacing: service.expandedGeometry.headerCameraGap > 0 ? 0 : 6) {
            let quickActions = NotchQuickAccessConfiguration.current().actions
            HStack(spacing: 6) {
                if service.showingSections {
                    NotchIconButton(symbol: "chevron.left", title: l10n.s.obBack, action: service.toggleSections)
                    if service.expandedGeometry.headerCameraGap == 0 {
                        Text(text.sectionsTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                            .layoutPriority(-1)
                    }
                    // Beside the camera the field takes the rest of its side,
                    // stopping a little short of the cutout.
                    NotchSectionSearch(service: service,
                                       maximumFieldWidth: service.expandedGeometry.headerCameraGap > 0 ? .infinity : 150)
                        .padding(.trailing, service.expandedGeometry.headerCameraGap > 0 ? 6 : 0)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if showsDetail || service.modules.isEmpty {
                    if showsDetail {
                        NotchIconButton(symbol: "chevron.left", title: l10n.s.obBack, action: service.goBack)
                    }
                    Text(service.detailTitle)
                        .font(Font(NotchLayout.detailTitleFont as CTFont))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    pageTitle(quickActions: quickActions)
                }
            }
            .frame(width: service.expandedGeometry.headerCameraGap > 0 ? (service.contentSize.width - service.expandedGeometry.headerCameraGap) / 2 : nil,
                   alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Keep search mounted so a media key never discards its focus.
            .opacity(topFeedback == nil ? 1 : 0)
            .allowsHitTesting(topFeedback == nil)
            .accessibilityHidden(topFeedback != nil)
            .overlay(alignment: .leading) {
                if let notice = topFeedback { NotchExpandedLevelView(notice: notice) }
            }
            .clipped()
            if service.expandedGeometry.headerCameraGap > 0 {
                Color.clear.frame(width: service.expandedGeometry.headerCameraGap)
            }
            HStack(spacing: 6) {
                if service.selected == .captures, !showsDetail, !service.showingSections,
                   let actions = service.captureActions {
                    actions.fixedSize()
                    overflowMenu(items: overflowItems(tools: false, clear: false))
                } else if service.expandedGeometry.headerCameraGap > 0 {
                    cameraHeaderActions
                } else {
                    headerActions(quickActions: quickActions)
                }
            }
            .frame(width: service.expandedGeometry.headerCameraGap > 0 ? (service.contentSize.width - service.expandedGeometry.headerCameraGap) / 2 : nil,
                   alignment: .trailing)
        }
        .frame(height: service.expandedGeometry.headerRowHeight)
        .contentShape(Rectangle())
        // Each move reports, not only a crossing. After the watch below hides
        // the actions, SwiftUI may still count the pointer as inside and would
        // never report it entering again.
        .onContinuousHover { phase in
            switch phase {
            case .active: if !headerHovered { headerHovered = true }
            case .ended: headerHovered = false
            }
        }
        .background { NotchHoverExitWatch(active: headerHovered) { headerHovered = false } }
        .onAppear { UpdateService.shared.checkIfStale() }
        // Collapsing under the pointer takes the row away without a final
        // hover(false); the next opening starts with the actions out of sight.
        .onDisappear { headerHovered = false }
    }

    /// A page's title with the sections button before it and, on the clipboard
    /// page, the magnifier after it where the island has room for it: exactly
    /// what `NotchLayout.pageTitleWidth` counts, since a title the island places
    /// beside the camera gets only that much room. Anything more, a spacer's
    /// spacing included, would cut it.
    private func pageTitle(quickActions: [NotchQuickAction]) -> some View {
        HStack(spacing: 6) {
            if !quickActions.contains(.explore) {
                NotchIconButton(symbol: "square.grid.2x2", title: text.sectionsTitle, action: service.toggleSections)
            }
            Text(service.selected.title(l10n.language))
                .font(Font(NotchLayout.headerTitleFont as CTFont))
                .lineLimit(1)
            if showsClipboardActions, service.clipboardHeaderShowsSearch {
                NotchIconButton(symbol: "magnifyingglass", title: FeatureStrings.clipboard(l10n.language).search,
                                action: service.requestClipboardSearch)
            }
        }
    }

    /// The island's history page shows only the cards, so its clear action
    /// sits in the header, where the panel's own header keeps it.
    private var showsCapturesClear: Bool {
        service.selected == .captures && service.captureContent == nil && !showsDetail
            && !service.showingSections && !service.modules.isEmpty
    }

    /// The clipboard page keeps its search and filter in the header, so the
    /// entries have the rows they would take.
    private var showsClipboardActions: Bool {
        service.selected == .clipboard && !showsDetail && !service.showingSections && !service.modules.isEmpty
    }

    /// The clipboard's filter, clearing and history window join the header's
    /// own buttons. Where all of them would cut the title, as in a narrow
    /// island, the header gathers them in the menu it shows beside the camera.
    private func clipboardActionsInMenu(quickActions: [NotchQuickAction]) -> Bool {
        guard showsClipboardActions else { return false }
        // An offered or running update draws its label in this row too, as wide
        // as its language makes it, so the clipboard's three wait in the menu
        // while it shows rather than cut the title.
        if case .available = updates.state { return true }
        if updates.state.isInProgress { return true }
        // The clipboard's three and Collapse, and Keep open and Settings unless they float.
        let buttons = 4 + [NotchQuickAction.pin, .settings].filter { !quickActions.contains($0) }.count
        let title = NotchLayout.headerTitleWidth(service.selected.title(l10n.language),
                                                 button: !quickActions.contains(.explore))
            + (service.clipboardHeaderShowsSearch ? NotchLayout.headerSearchWidth : 0)
        return title + 6 + CGFloat(buttons) * 28 + CGFloat(buttons - 1) * 6 > service.contentSize.width
    }

    /// Notifications show only cards too; every row of height is theirs.
    private var showsNotificationsClear: Bool {
        service.selected == .notifications && !showsDetail
            && !service.showingSections && !service.modules.isEmpty
    }

    private var cameraHeaderActions: some View {
        ViewThatFits(in: .horizontal) {
            cameraHeaderActions(compactUpdate: false).fixedSize(horizontal: true, vertical: false)
            cameraHeaderActions(compactUpdate: true).fixedSize(horizontal: true, vertical: false)
        }
    }

    private func cameraHeaderActions(compactUpdate: Bool) -> some View {
        HStack(spacing: 6) {
            NotchUpdateControl(action: service.showUpdate, compact: compactUpdate)
            overflowMenu(items: overflowItems(
                tools: service.selected == .tools && !showsDetail && !service.showingSections && launcher.activeUtility == nil,
                clear: showsCapturesClear, clearNotifications: showsNotificationsClear, clipboard: showsClipboardActions))
        }
    }

    /// The header's overflow entries, each with the glyph its own button
    /// wears when the pointer row shows them separately.
    private func overflowItems(tools: Bool, clear: Bool, clearNotifications: Bool = false,
                               clipboard: Bool = false) -> [NotchMenuItem] {
        var items: [NotchMenuItem] = []
        if tools {
            items.append(NotchMenuItem(title: text.customizeTools, checked: launcher.isEditing,
                                       symbol: "slider.horizontal.3") { launcher.isEditing.toggle() })
        }
        if clear {
            // As the header draws, the pointer on its way to this menu included,
            // and again when chosen: this view does not observe the history.
            let empty = { RecentCapturesView.visible(RecentCaptureService.shared.entries).isEmpty }
            items.append(NotchMenuItem(title: FeatureStrings.recentCaptures(l10n.language).clear, symbol: "trash",
                                       enabled: !empty(), action: {
                guard !empty() else { return }
                RecentCapturesView.confirmClearAboveIsland()
            }))
        }
        if clearNotifications {
            // Checked as the header draws and again when chosen, like the
            // captures entry: this view does not observe the notification service.
            let notifications = NotchNotificationService.shared
            let unavailable = { notifications.items.isEmpty || notifications.openingID != nil }
            items.append(NotchMenuItem(title: FeatureStrings.notchNotifications(l10n.language).clearAll, symbol: "trash",
                                       enabled: !unavailable(), action: {
                guard !unavailable() else { return }
                NotchClearNotificationsButton.confirmClearAboveIsland()
            }))
        }
        if clipboard {
            // The clipboard's own header buttons, which the header beside the
            // camera, or one too narrow, has no room for. Clearing is checked
            // as the header draws and again when chosen, like the entries above.
            let strings = FeatureStrings.clipboard(l10n.language)
            let history = ClipboardHistoryService.shared
            // A title with room beside the camera for itself alone leaves the
            // magnifier here; typing still opens the search as well.
            if !service.clipboardHeaderShowsSearch {
                items.append(NotchMenuItem(title: strings.search, symbol: "magnifyingglass",
                                           action: service.requestClipboardSearch))
            }
            items.append(NotchMenuItem(title: strings.pinned, checked: service.clipboardPinnedOnly,
                                       symbol: "line.3.horizontal.decrease.circle") { service.clipboardPinnedOnly.toggle() })
            items.append(NotchMenuItem(title: strings.clearRecent, symbol: "trash", enabled: !history.recentEntries.isEmpty,
                                       action: NotchClipboardHeaderActions.confirmClearRecent))
            items.append(NotchMenuItem(title: strings.title, symbol: "arrow.up.forward.app") {
                service.perform { history.showHistoryWindow(preferNotch: false) }
            })
        }
        if !items.isEmpty { items.append(.separator) }
        items.append(NotchMenuItem(title: service.pinned ? text.unpin : text.pin,
                                   symbol: service.pinned ? "pin.slash" : "pin") { service.pinned.toggle() })
        items.append(NotchMenuItem(title: l10n.s.menuSettings, symbol: "gearshape", action: service.openSettings))
        items.append(NotchMenuItem(title: text.collapse, symbol: "chevron.up", action: service.collapse))
        return items
    }

    /// A native menu drawn in the island's dark appearance, so it reads as part
    /// of it, and each entry carries its glyph.
    private func overflowMenu(items: [NotchMenuItem]) -> some View {
        NotchMenuButton(title: text.title, items: items, cornerRadius: 8) {
            Image(systemName: service.pinned ? "pin.fill" : "ellipsis")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    /// The header's actions keep their room but stay out of sight until the
    /// pointer reaches the row: a title, not a toolbar. An available update
    /// leaves a dot so it is never missed, and a download stays in view.
    /// The fade follows the value instead of the hover callback's transaction,
    /// which reached the screen without its animation once the island was key.
    private func headerActions(quickActions: [NotchQuickAction]) -> some View {
        let updating = updates.state.isInProgress
        let revealed = headerHovered || updating
        return HStack(spacing: 6) {
            NotchUpdateControl(action: service.showUpdate)
            if clipboardActionsInMenu(quickActions: quickActions) {
                overflowMenu(items: overflowItems(tools: false, clear: false, clipboard: true))
            } else {
                if service.selected == .tools, !service.showingAppPanel, !service.showingSections, service.selectedMetric == nil,
                   !service.modules.isEmpty, launcher.activeUtility == nil {
                    NotchIconButton(symbol: launcher.isEditing ? "checkmark" : "slider.horizontal.3",
                                    title: text.customizeTools, selected: launcher.isEditing) {
                        withAnimation(.easeOut(duration: 0.15)) { launcher.isEditing.toggle() }
                    }
                }
                if showsCapturesClear { NotchClearCapturesButton() }
                if showsClipboardActions { NotchClipboardHeaderActions(service: service) }
                if showsNotificationsClear { NotchClearNotificationsButton() }
                // Keeping the island open is one click, like the floating buttons;
                // a header button steps aside when the same action floats beside it.
                if !quickActions.contains(.pin) {
                    NotchIconButton(symbol: service.pinned ? "pin.fill" : "pin",
                                    title: service.pinned ? text.unpin : text.pin, selected: service.pinned) {
                        service.pinned.toggle()
                    }
                }
                if !quickActions.contains(.settings) {
                    NotchIconButton(symbol: "gearshape", title: l10n.s.menuSettings, action: service.openSettings)
                }
                NotchIconButton(symbol: "chevron.up", title: text.collapse, action: service.collapse)
            }
        }
        .opacity(revealed ? 1 : 0)
        .overlay(alignment: .trailing) {
            if !revealed {
                HStack(spacing: 5) {
                    if case .available(let version) = updates.state {
                        Circle()
                            .fill(UpdateServiceSupport.SemanticVersion(raw: version)?.isPrerelease == true ? Color.orange : Color.blue)
                            .frame(width: 6, height: 6)
                    }
                    // A kept-open island says so at rest, not only under the pointer.
                    if service.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.35))
                        .frame(width: 28, height: 28)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: revealed)
    }

    private var navigationTitle: String {
        let destination = service.reopeningDestination
        return destination.appPanel || destination.sections
            ? text.sectionsTitle : destination.module.title(l10n.language)
    }

    private var navigation: some View {
        Button(action: service.toggleSections) {
            HStack(spacing: 9) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                Text(navigationTitle)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: NotchLayout.navigationHeight)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: 12, lifts: false))
        .accessibilityLabel(text.switchSection)
        .accessibilityValue(navigationTitle)
        .accessibilityIdentifier("notch.navigation")
        .help(text.switchSection + "  ⌘K")
    }

    @ViewBuilder private var content: some View {
        if service.showingAppPanel {
            MenuPanelView(notchSize: pageSize).showsPanelReadings()
        } else if let metric = service.selectedMetric {
            MetricDetailView(kind: metric).showsPanelReadings()
        } else if service.modules.isEmpty {
            NotchEmptyView(symbol: "slider.horizontal.3", message: text.empty)
        } else {
            switch service.selected {
            case .timer: NotchTimerView(size: pageSize)
            case .camera: NotchCameraView(size: pageSize)
            case .notifications: NotchNotificationsView(size: pageSize)
            case .downloads: NotchDownloadsView(size: pageSize)
            case .calendar: NotchCalendarView(size: pageSize)
            case .controls: NotchControlsView(service: service, size: pageSize)
            case .mixer: NotchMixerView(size: pageSize)
            case .music: NotchMusicView(size: pageSize, extrasHeight: service.geometry.musicExtrasHeight)
            case .clipboard: NotchClipboardView(service: service, size: pageSize)
            case .captures:
                if let capture = service.captureContent {
                    capture.frame(maxWidth: .infinity)
                } else {
                    RecentCapturesView(onClose: nil, notchSize: pageSize)
                }
            case .files: NotchFilesView(service: service)
            case .system:
                NotchSystemView(size: pageSize) { service.showMetric($0) }
            case .tools: QuickLauncherView(notchSize: pageSize)
            case .scratchpad: NotchScratchpadView(service: service)
            case .agents: NotchAgentsView(size: pageSize)
            case .watch: NotchWatchView(size: pageSize)
            }
        }
    }
}

/// AppKit reports hover from the moves the island's window receives, and the
/// window server sends it none over the window's clear pixels. A pointer that
/// left the header across them, above a floating capsule or toward the side
/// buttons, was never reported gone, so the row's actions stayed in view.
/// While the row reads as hovered, every move is checked against it here.
private struct NotchHoverExitWatch: NSViewRepresentable {
    let active: Bool
    let exited: () -> Void

    func makeNSView(context: Context) -> NotchHoverExitView { NotchHoverExitView() }
    func updateNSView(_ view: NotchHoverExitView, context: Context) {
        view.exited = exited
        view.watch(active)
    }
    static func dismantleNSView(_ view: NotchHoverExitView, coordinator: ()) { view.watch(false) }
}

private final class NotchHoverExitView: NSView {
    var exited: (() -> Void)?
    private var monitors: [Any] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    deinit { monitors.forEach(NSEvent.removeMonitor) }

    /// Nothing is watched at rest.
    func watch(_ active: Bool) {
        guard active else {
            monitors.forEach(NSEvent.removeMonitor)
            monitors.removeAll()
            return
        }
        guard monitors.isEmpty else { return }
        // A drag moves the pointer without mouse-moved events.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in self?.check() }) {
            monitors.append(token)
        }
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.check()
            return event
        }) { monitors.append(token) }
    }

    private func check() {
        // The pointer on a screen's top row reports y == maxY, which
        // `contains` excludes and NSMouseInRect keeps.
        guard let window,
              !NSMouseInRect(NSEvent.mouseLocation, window.convertToScreen(convert(bounds, to: nil)), false) else { return }
        exited?()
    }
}

/// Observes the history on its own, so a new capture does not redraw the island.
private struct NotchClearCapturesButton: View {
    @ObservedObject private var history = RecentCaptureService.shared
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        NotchIconButton(symbol: "trash", title: FeatureStrings.recentCaptures(l10n.language).clear,
                        action: RecentCapturesView.confirmClearAboveIsland)
            .disabled(RecentCapturesView.visible(history.entries).isEmpty)
    }
}



private extension UpdateService.State {
    /// A download or install stays in view; an offer waits behind the dot.
    var isInProgress: Bool {
        switch self {
        case .downloading, .installing: return true
        default: return false
        }
    }
}

/// The charge the closed island rests with, beside a camera or in the capsule.
enum NotchRestingBattery {
    /// Both halves of the charge turn amber, then red, together as it runs low.
    static func tint(for power: PowerReading, tint: Bool, threshold: Int,
                     early: Bool, earlyThreshold: Int) -> Color {
        switch NotchSupport.batteryWarning(percent: power.chargePercent,
                                           externalConnected: power.externalConnected,
                                           tint: tint, threshold: threshold,
                                           early: early, earlyThreshold: earlyThreshold) {
        case .low: return .red
        case .early: return .orange
        case .none: return .white.opacity(0.9)
        }
    }

    /// The icon empties with the charge, as the menu bar's does.
    static func symbol(for power: PowerReading) -> String {
        BatteryPowerSupport.menuBarSymbol(percent: power.chargePercent ?? 100,
                                          isCharging: power.isCharging,
                                          externalConnected: power.externalConnected)
    }
}

/// The closed island at rest beside a camera: the wings with the charge,
/// the song or the AI allowance the person chose, when the menus leave room.
/// The companion rests in a wing when nothing else is there, and walks
/// through on its visits.
struct NotchRestingStrip: View {
    @ObservedObject var service: NotchService
    /// Another display's strip, when the island shows on every display.
    var displayGeometry: NotchGeometry? = nil
    @ObservedObject private var music = NowPlayingService.shared
    @AppStorage(DefaultsKey.notchLowBatteryTint) private var lowBatteryTint = false
    @AppStorage(DefaultsKey.notchLowBatteryThreshold) private var lowBatteryThreshold = NotchSupport.defaultLowBatteryThreshold
    @AppStorage(DefaultsKey.notchLowBatteryEarly) private var earlyBatteryWarning = false
    @AppStorage(DefaultsKey.notchLowBatteryEarlyThreshold) private var earlyBatteryThreshold = NotchSupport.defaultEarlyBatteryThreshold
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var geometry: NotchGeometry { displayGeometry ?? service.geometry }

    private var batteryTint: Color {
        NotchRestingBattery.tint(for: service.power, tint: lowBatteryTint, threshold: lowBatteryThreshold,
                                 early: earlyBatteryWarning, earlyThreshold: earlyBatteryThreshold)
    }

    private var batterySymbol: String { NotchRestingBattery.symbol(for: service.power) }

    /// Centre battery content inside the wing's visible area, past its curved shoulder.
    private var restingBatteryInset: CGFloat {
        // Leave enough of the 44-point wing for the full 100% label at every height.
        min(16, NotchLayout.shoulder(height: geometry.stripHeight) + NotchLayout.compactEdgeGap)
    }

    /// A visit walks over what the island rests with, which steps aside
    /// meanwhile. Reacting in its own wing, it takes only that one, as over
    /// an activity, and the other side stays in view.
    private func wingStepsAside(_ side: NotchMascotSide) -> Bool {
        guard service.mascotStepsAside, !service.mascotAtRest else { return false }
        return service.mascotVisit?.kind.takesOnlyItsWing != true || side == service.mascotSide
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                if service.idleContent != .none, geometry.restingWingWidth > 0 {
                    // Each wing keeps its width even when it has nothing to
                    // show, or the other one slides toward the camera.
                    ZStack(alignment: .trailing) {
                        Color.clear
                        switch service.idleContent {
                        case .music:
                            if let artwork = music.artworkImage {
                                Image(nsImage: artwork).resizable().scaledToFill()
                                    .frame(width: min(22, geometry.stripHeight - 6), height: min(22, geometry.stripHeight - 6))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        case .battery:
                            Image(systemName: batterySymbol).font(.system(size: 12))
                                .foregroundStyle(batteryTint)
                                .padding(.leading, restingBatteryInset)
                        case .agents:
                            NotchAgentRestingWing(leading: true)
                                .padding(.leading, restingBatteryInset)
                        case .none: EmptyView()
                        }
                    }
                    .frame(width: geometry.restingWingWidth)
                    .opacity(wingStepsAside(.left) ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: wingStepsAside(.left))
                    Color.clear.frame(width: geometry.cameraWidth)
                    ZStack(alignment: .leading) {
                        Color.clear
                        switch service.idleContent {
                        case .music:
                            if music.playback?.isPlaying == true {
                                NotchLiveEqualizerBars(bars: 3, barWidth: 2, height: 11,
                                                       tint: music.artworkTint?.color ?? .white)
                            }
                        case .battery:
                            if let percent = service.power.chargePercent {
                                Text("\(percent)%").font(.system(size: 9, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(batteryTint)
                                    .lineLimit(1)
                                    .padding(.trailing, restingBatteryInset)
                            }
                        case .agents:
                            NotchAgentRestingWing(leading: false)
                                .padding(.trailing, restingBatteryInset)
                        case .none: EmptyView()
                        }
                    }
                    .frame(width: geometry.restingWingWidth)
                    .opacity(wingStepsAside(.right) ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: wingStepsAside(.right))
                } else { Color.clear }
            }
            if service.mascotShows(on: geometry) {
                NotchMascotTrackView(look: NotchMascotSupport.look(),
                                     track: NotchMascotSupport.track(stripWidth: geometry.collapsed.width,
                                                                     stripHeight: geometry.stripHeight,
                                                                     wing: geometry.restingWingWidth,
                                                                     cameraWidth: geometry.cameraWidth, floats: false,
                                                                     bodyHeight: geometry.stripBodyHeight,
                                                                     side: service.mascotSide),
                                     rests: service.mascotAtRest, visit: service.mascotVisit,
                                     mood: service.mascotRestingMood, reaction: service.mascotReaction,
                                     yieldsToActivities: true)
                    .frame(width: geometry.collapsed.width, height: geometry.stripHeight)
                    // The window's own layer shows it while the island closes around it.
                    .opacity(service.mascotBridging && displayGeometry == nil ? 0 : 1)
                    .animation(nil, value: service.mascotBridging)
                    .allowsHitTesting(false)
            }
            // The friend that lives with it rests in the other wing.
            if service.mascotFriendRests(on: geometry), let friend = service.mascotFriendLook {
                let track = service.mascotFriendTrack(on: geometry)
                NotchMascotTrackView(look: friend, track: track, rests: true, visit: nil,
                                     mood: service.mascotRestingMood, reaction: service.mascotFriendReaction,
                                     yieldsToActivities: true, isFriend: true)
                    .frame(width: track.width, height: track.height)
                    .opacity(service.mascotFriendSteppedAside ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: service.mascotFriendSteppedAside)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            // What they toss to each other across the camera as they play,
            // or what one does with the thing it wears, alone.
            if service.mascotIslandFlight != nil || service.mascotIslandBurst != nil || service.mascotIslandMarker != nil {
                let leaderTrack = NotchMascotSupport.track(stripWidth: geometry.collapsed.width,
                                                           stripHeight: geometry.stripHeight,
                                                           wing: geometry.restingWingWidth,
                                                           cameraWidth: geometry.cameraWidth,
                                                           floats: false,
                                                           bodyHeight: geometry.stripBodyHeight,
                                                           side: service.mascotSide)
                let friend = service.mascotFriendRests(on: geometry) ? service.mascotFriendLook : nil
                NotchMascotIslandPlayLayer(flight: service.mascotIslandFlight, burst: service.mascotIslandBurst,
                                           marker: service.mascotIslandMarker,
                                           leader: leaderTrack,
                                           friend: friend == nil ? leaderTrack : service.mascotFriendTrack(on: geometry),
                                           leaderLook: NotchMascotSupport.look(),
                                           friendLook: friend ?? NotchMascotSupport.look())
                    .frame(width: geometry.collapsed.width, height: geometry.stripHeight)
            }
        }
        .foregroundStyle(.white.opacity(0.9))
        // The strip stays in its band at the top: hover grows the island
        // around it, and centring it in the taller shape dropped it half
        // the growth in one frame.
        .frame(height: geometry.stripHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .accessibilityHidden(true)
    }
}


extension NotchModule: PanelOrderItem {
    func title(_ language: AppLanguage) -> String {
        switch self {
        case .timer: return FeatureStrings.notchActivities(language).timer
        case .camera: return FeatureStrings.notchActivities(language).camera
        case .notifications: return FeatureStrings.notchNotifications(language).title
        case .downloads: return FeatureStrings.notchFiles(language).downloadsTitle
        case .calendar: return FeatureStrings.notchCalendar(language).title
        case .controls: return FeatureStrings.notch(language).controls
        case .mixer: return Strings.localized(language).mixerSection
        case .music: return FeatureStrings.radialMenu(language).mediaNowPlaying
        case .clipboard: return FeatureStrings.clipboard(language).title
        case .captures: return FeatureStrings.recentCaptures(language).title
        case .files: return Strings.localized(language).shelfName
        case .system: return FeatureStrings.notch(language).system
        case .tools: return Strings.localized(language).launcherName
        case .scratchpad: return FeatureStrings.scratchpad(language).pageTitle
        case .agents: return FeatureStrings.notchAgents(language).title
        case .watch: return FeatureStrings.notchWatch(language).title
        }
    }
}

/// A page may draw into the island's own margins and behind its header, which
/// the silhouette already bounds: the artwork's halo and hover growth fade out
/// there instead of ending at a hard edge. The header stays above the page.
private struct NotchPageClip: Shape {
    /// From the top of the page to the top of the island.
    let top: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX - NotchLayout.horizontalInset, y: rect.minY - top,
                    width: rect.width + NotchLayout.horizontalInset * 2,
                    height: rect.height + top + NotchLayout.bottomInset))
    }
}

/// The strip the picker shows, a new one for each choice.
private struct NotchPickedStrip: Hashable {
    let activity: NotchCompactActivity
    let companion: NotchCompactActivity?
}

/// Named choices appear below the camera, with the current activity highlighted.
struct NotchActivityPicker: View {
    @Namespace private var choice
    /// One highlight glides under the pointer from choice to choice rather
    /// than each lighting up on its own.
    @State private var hovered: NotchCompactActivity?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let activities: [NotchCompactActivity]
    let selected: NotchCompactActivity
    let combinations: [NotchActivityCombination]
    let combination: NotchActivityCombination?
    let columns: Int
    let language: AppLanguage
    let select: (NotchCompactActivity) -> Void
    let combine: (NotchActivityCombination) -> Void

    var body: some View {
        VStack(spacing: NotchActivityPickerLayout.spacing) {
            individualChoices
            if !combinations.isEmpty {
                Menu {
                    ForEach(combinations) { pair in
                        Button { combine(pair) } label: {
                            Label(pair.title(language),
                                  systemImage: combination == pair ? "checkmark" : pair.companion.symbol)
                        }
                    }
                } label: {
                    Label(combination?.title(language) ?? FeatureStrings.notch(language).combineActivities,
                          systemImage: combination == nil ? "plus" : "checkmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(combination == nil ? 0.75 : 1))
                        .frame(height: NotchActivityPickerLayout.combinationHeight)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("notch.activity.combine")
            }
        }
    }

    private var individualChoices: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: NotchActivityPickerLayout.spacing),
                                 count: columns), spacing: NotchActivityPickerLayout.spacing) {
            ForEach(activities) { activity in
                let chosen = activity == selected && combination == nil
                Button { select(activity) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: activity.symbol)
                        Text(activity.title(language)).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity)
                    .frame(height: NotchActivityPickerLayout.rowHeight)
                    .foregroundStyle(chosen ? Color.black : Color.white)
                    .background {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.12))
                            if hovered == activity, !chosen {
                                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.14))
                                    .matchedGeometryEffect(id: "hover", in: choice)
                            }
                            if chosen {
                                RoundedRectangle(cornerRadius: 8).fill(Color.white)
                                    .matchedGeometryEffect(id: "choice", in: choice)
                            }
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    let next = inside ? activity : (hovered == activity ? nil : hovered)
                    guard next != hovered else { return }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.7)) { hovered = next }
                }
                .accessibilityLabel(activity.title(language))
                .accessibilityAddTraits(chosen ? .isSelected : [])
                .accessibilityIdentifier("notch.activity.\(activity.rawValue)")
            }
        }
    }
}
