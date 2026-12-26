// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// Where the popup body lives: inside the anchored popover (regular ↔ mini
/// morph) or inside the detached floating window (always the artwork-first
/// layout, scaled by the size preset).
enum NowPlayingPopupCluster {
    case popover
    case detached
}

/// The now-playing popup body: an ambient blurred backdrop of the cover, a
/// large artwork tile that reveals each new track, the track metadata with a
/// seekable progress bar, and transport controls. Two layouts share one
/// animation pipeline — the wide regular card and the square mini card — and
/// the same view also fills the detached floating window.
struct NowPlayingPopupView: View {
    static let miniSize = NSSize(width: 380, height: 470)
    /// The mini card is square-proportioned with full controls headroom.
    static let miniChromeMargin: CGFloat = 160
    private static let backdropMaxOpacity: Double = 0.24

    var cluster: NowPlayingPopupCluster = .popover

    @ObservedObject private var controller = NowPlayingPopupController.shared
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var service = NowPlayingService.shared
    @ObservedObject private var lyricsCenter = NowPlayingLyricsCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var animatedArtworkCenter = NowPlayingAnimatedArtworkCenter.shared
    @AppStorage(DefaultsKey.nowPlayingOpenInApp) private var openInApp = true
    @AppStorage(DefaultsKey.nowPlayingShowArtwork) private var showArtwork = true
    @AppStorage(DefaultsKey.nowPlayingArtworkAnimation) private var animateArtwork = true
    @AppStorage(DefaultsKey.nowPlayingAnimatedArtwork) private var animatedArtwork = true
    @AppStorage(DefaultsKey.nowPlayingTheme) private var themeStyle = NowPlayingThemeStyle.artworkAdaptive.rawValue
    @AppStorage(DefaultsKey.nowPlayingArtworkColorIntensity) private var colorIntensity: Double = 1.0
    @AppStorage(DefaultsKey.nowPlayingArtworkBlend) private var artworkBlend: Double = 0.28

    // The artwork currently on screen; kept in view state so the outgoing
    // cover can be crossfaded underneath the incoming one.
    @State private var displayedArtwork: NSImage?
    @State private var outgoingArtwork: NSImage?
    @State private var outgoingOpacity: Double = 0
    @State private var currentBackdropOpacity: Double = 1
    @State private var backdropTeardown: DispatchWorkItem?
    // Fade-in reveal of the hero tile.
    @State private var revealOpacity: Double = 1
    @State private var revealScale: CGFloat = 1
    @State private var revealBlur: CGFloat = 0
    // Suppress the transition for the very first display of a popup open.
    @State private var hasDisplayedArtwork = false

    // Layout crossfade between the regular and the mini card.
    @State private var regularOpacity: Double = 1
    @State private var miniOpacity: Double = 0
    @State private var mountedLayouts: Set<NowPlayingPopupLayout> = []
    @State private var layoutTeardown: DispatchWorkItem?
    @State private var hasCrossfadedLayout = false
    // Invalidates in-flight crossfade delays when a new morph starts.
    @State private var crossfadeGeneration = 0

    @State private var isSeeking = false
    @State private var seekPosition: TimeInterval = 0
    @State private var seekResetWork: DispatchWorkItem?
    @State private var isHovering = false

    private var strings: NowPlayingStrings {
        FeatureStrings.nowPlaying(l10n.language)
    }

    private var currentTrackIdentityKey: String {
        "\(service.snapshot.displayTitle)|\(service.snapshot.displayArtist)|\(service.snapshot.duration ?? 0)"
    }

    /// The editorial animated artwork stream for the current track; nil
    /// keeps the static cover. Only live while the setting is on.
    private var animatedStreamURL: URL? {
        animatedArtwork && !reduceMotion ? animatedArtworkCenter.streamURL : nil
    }

    /// The layout currently on top: the popover morphs between both, the
    /// detached window is always artwork-first.
    private var activeLayout: NowPlayingPopupLayout {
        if cluster == .detached { return .mini }
        return controller.isMini ? .mini : .regular
    }

    /// The regular card follows the artwork size setting; mini stays square.
    private var regularSize: NSSize { NowPlayingPopupController.regularSize }

    private var cardSize: NSSize {
        if cluster == .detached {
            return controller.detachedSize.size
        }
        if controller.isMini { return Self.miniSize }
        var size = regularSize
        // The details pane stacks under the hero and stretches the card.
        if controller.detailsExpanded {
            size.height += NowPlayingPopupController.detailsPaneHeight
        }
        return size
    }

    /// The pane only exists in the anchored popover's regular layout.
    private var detailsPaneVisible: Bool {
        cluster == .popover && !controller.isMini && controller.detailsExpanded
    }

    var body: some View {
        Group {
            if service.snapshot.hasTrack {
                trackBody
            } else {
                emptyState
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(alignment: .topTrailing) { hoverCluster }
        .onHover { isHovering = $0 }
        .contextMenu {
            if cluster == .detached {
                Picker(strings.sizeLabel, selection: $controller.detachedSize) {
                    Text(strings.sizeSmall).tag(NowPlayingPopupController.DetachedSize.small)
                    Text(strings.sizeMedium).tag(NowPlayingPopupController.DetachedSize.medium)
                    Text(strings.sizeLarge).tag(NowPlayingPopupController.DetachedSize.large)
                }
                Toggle(strings.alwaysOnTopLabel, isOn: $controller.detachedOnTop)
                Divider()
                Button(strings.closeLabel) {
                    controller.closeDetached()
                }
            } else {
                Button(controller.isMini ? strings.regularModeLabel : strings.miniModeLabel) {
                    controller.toggleMini()
                }
                Button(strings.detachLabel) {
                    controller.detachPopover()
                }
            }
            if service.snapshot.appBundleID != nil {
                Divider()
                Button(strings.openInAppLabel) {
                    service.openSourceApp()
                }
            }
        }
        // The corner buttons exist only under the pointer; VoiceOver and the
        // keyboard reach the same actions on the card itself.
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            if cluster == .popover {
                if !controller.isMini {
                    Button(strings.lyricsTab) { controller.toggleDetailsPane(tab: .lyrics) }
                    Button(strings.creditsTab) { controller.toggleDetailsPane(tab: .credits) }
                }
                Button(controller.isMini ? strings.regularModeLabel : strings.miniModeLabel) { controller.toggleMini() }
                Button(strings.detachLabel) { controller.detachPopover() }
            } else {
                Button(strings.sizeSmall) { controller.detachedSize = .small }
                Button(strings.sizeMedium) { controller.detachedSize = .medium }
                Button(strings.sizeLarge) { controller.detachedSize = .large }
                Button(strings.alwaysOnTopLabel) { controller.detachedOnTop.toggle() }
                Button(strings.closeLabel) { controller.closeDetached() }
            }
        }
        // Esc closes the detached window without the pointer over its button.
        .onExitCommand {
            if cluster == .detached { controller.closeDetached() }
        }
        .onChange(of: service.artworkIdentity) { oldIdentity, _ in
            guard hasDisplayedArtwork else {
                displayedArtwork = service.artworkImage
                return
            }
            transitionArtwork(from: oldIdentity)
        }
        .onChange(of: currentTrackIdentityKey) { _, _ in
            isSeeking = false
            NowPlayingLyricsCenter.shared.cancelInflight()
            syncLyricsIfVisible()
        }
        .onChange(of: service.snapshot.elapsed) { _, newElapsed in
            if isSeeking {
                let elapsed = newElapsed ?? 0.0
                if abs(Double(elapsed) - Double(seekPosition)) <= 2.5 {
                    isSeeking = false
                }
            }
        }
        .onChange(of: controller.isMini) { _, toMini in
            guard cluster == .popover, hasCrossfadedLayout else { return }
            crossfadeLayout(toMini: toMini)
        }
        .onChange(of: controller.detailsExpanded) { _, _ in
            syncLyricsIfVisible()
        }
        .onChange(of: controller.detailsTab) { _, _ in
            syncLyricsIfVisible()
        }
        .onAppear {
            displayedArtwork = service.artworkImage
            hasDisplayedArtwork = true
            outgoingArtwork = nil
            currentBackdropOpacity = 1
            settleReveal()
            mountedLayouts = [activeLayout]
            regularOpacity = activeLayout == .regular ? 1 : 0
            miniOpacity = activeLayout == .mini ? 1 : 0
            hasCrossfadedLayout = true
            syncLyricsIfVisible()
        }
    }

    /// Keeps the lyrics lookup live exactly while the pane shows them: on
    /// open, on tab switch and on every track change. In-flight requests for
    /// a previous track are cancelled first.
    private func syncLyricsIfVisible() {
        guard detailsPaneVisible,
              controller.detailsTab == .lyrics,
              service.snapshot.hasTrack else { return }
        let snapshot = service.snapshot
        let playback = service.playback
        lyricsCenter.ensureLyrics(title: snapshot.displayTitle,
                                  artist: snapshot.artist ?? "",
                                  album: snapshot.album ?? "",
                                  duration: snapshot.duration,
                                  bundleID: snapshot.appBundleID,
                                  position: playback?.hasPosition == true ? playback?.position(at: Date()) : nil)
    }

    /// The detached window is borderless, so it paints its own card surface;
    /// the popover brings its own chrome.
    @ViewBuilder
    private var cardBackground: some View {
        if cluster == .detached {
            Rectangle().fill(.regularMaterial)
        }
    }

    // MARK: - Layouts

    private var trackBody: some View {
        ZStack(alignment: .top) {
            if cluster == .detached {
                miniBody(width: cardSize.width, height: cardSize.height)
            } else {
                if mountedLayouts.contains(.regular) {
                    regularBody
                        .opacity(regularOpacity)
                }
                if mountedLayouts.contains(.mini) {
                    miniBody(width: Self.miniSize.width, height: Self.miniSize.height)
                        .opacity(miniOpacity)
                }
            }
        }
        .frame(width: cardSize.width, height: cardSize.height, alignment: .top)
    }

    /// The wide card: artwork tile left, metadata and progress right,
    /// transport row underneath.
    private var regularBody: some View {
        // cardSize already includes the details pane when it is expanded.
        let size = cardSize
        return ZStack(alignment: .top) {
            backdrop(width: size.width, height: size.height)
            VStack(spacing: 12) {
                HStack(spacing: 16) {
                    if showArtwork {
                        artworkTile(size: NowPlayingPopupController.artworkTileSize,
                                    cornerRadius: 16, outerRadius: 22)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        titleView(fontSize: 13, alignment: .leading)
                        Text(artistAlbumLine)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        progressView
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                controlsRow
                if detailsPaneVisible {
                    NowPlayingDetailsPane(snapshot: service.snapshot,
                                          strings: strings,
                                          selectedTab: controller.detailsTab,
                                          onSelectTab: { controller.detailsTab = $0 },
                                          lyricsState: lyricsCenter.paneState,
                                          lyricsPayload: lyricsCenter.payload,
                                          onRetryLyrics: syncLyricsIfVisible)
                        // Fill whatever vertical space the expanded card
                        // leaves under the controls row.
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)
                }
            }
            .padding(18)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    /// The artwork-first card used by mini mode and the detached
    /// window: dominant centered cover, metadata and transport below with generous headroom.
    private func miniBody(width: CGFloat, height: CGFloat) -> some View {
        let tileSize = max(110, width - Self.miniChromeMargin)
        return ZStack(alignment: .top) {
            backdrop(width: width, height: height)
            VStack(spacing: 8) {
                if showArtwork {
                    artworkTile(size: tileSize, cornerRadius: 18, outerRadius: 24)
                }
                titleView(fontSize: 14, alignment: .center)
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(artistAlbumLine)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 2)
                progressView
                Spacer(minLength: 2)
                controlsRow
            }
            .padding(18)
        }
        .frame(width: width, height: height, alignment: .top)
    }

    /// Ambient wash of the cover behind everything: the outgoing and the
    /// current image crossfade independently underneath the content.
    private func backdrop(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            if let outgoing = outgoingArtwork {
                backdropLayer(outgoing, width: width, height: height)
                    .opacity(outgoingOpacity)
            }
            if let current = displayedArtwork {
                backdropLayer(current, width: width, height: height)
                    .opacity(currentBackdropOpacity)
            }
            themeWash
        }
        .frame(width: width, height: height)
        .blur(radius: 26)
        .scaleEffect(1.12)
        .saturation(1.06)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func backdropLayer(_ image: NSImage, width: CGFloat, height: CGFloat) -> some View {
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: width, height: height)
            .clipped()
            .opacity(Self.backdropMaxOpacity)
    }

    /// The theme wash over the backdrop: the resolved theme's palette
    /// gradient (artwork-adaptive or preset, blended per settings), tinting
    /// the card the way PlayStatus tints its surfaces.
    private var themeWash: some View {
        let spec = NowPlayingThemeEngine.resolveTheme(
            style: NowPlayingThemeStyle(rawValue: themeStyle) ?? .artworkAdaptive,
            image: displayedArtwork,
            artworkColorIntensity: colorIntensity,
            artworkBlend: artworkBlend,
            cacheKey: "\(service.artworkIdentity)|\(themeStyle)|\(Int(colorIntensity * 100))|\(Int(artworkBlend * 100))"
        )
        let gradientColors = Array(spec.palette.prefix(3)).map { Color(nsColor: $0) }
        return LinearGradient(colors: gradientColors + [.clear],
                              startPoint: .topLeading,
                              endPoint: .bottomTrailing)
            .opacity(0.55)
    }

    /// The large cover: outer chrome ring, the image inset 6pt, a diffused
    /// glow bleeding past the edges and a deep shadow.
    private func artworkTile(size: CGFloat, cornerRadius: CGFloat, outerRadius: CGFloat) -> some View {
        ZStack {
            if let artwork = displayedArtwork {
                // Diffused glow just outside the tile.
                Image(nsImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .blur(radius: 18)
                    .opacity(0.55)
                // The editorial animated artwork, when the album has one,
                // crossfades in over the static cover once render-ready.
                NowPlayingArtworkStreamSurface(streamURL: animatedStreamURL) {
                    Image(nsImage: artwork)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.secondary.opacity(0.15))
                    .frame(width: size, height: size)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: size / 5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .shadow(color: .black.opacity(0.28), radius: 16, x: 0, y: 10)
        .opacity(revealOpacity)
        .scaleEffect(revealScale)
        .blur(radius: revealBlur)
        .accessibilityLabel("\(service.snapshot.displayTitle) — \(service.snapshot.displayArtist)")
    }

    /// The title is the affordance to jump into the app owning the session
    /// when that app can be resolved.
    private func titleView(fontSize: CGFloat, alignment: Alignment) -> some View {
        Group {
            if openInApp, service.snapshot.appBundleID != nil {
                Button {
                    service.openSourceApp()
                } label: {
                    Text(service.snapshot.displayTitle)
                        .font(.system(size: fontSize, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(strings.openInAppCaption)
            } else {
                Text(service.snapshot.displayTitle)
                    .font(.system(size: fontSize, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var artistAlbumLine: String {
        var line = service.snapshot.displayArtist
        if let album = service.snapshot.album, !album.isEmpty {
            line += " — \(album)"
        }
        return line
    }

    /// The service publishes a reading only when it changes, so the playhead
    /// moves on the reading's own clock, once a second while playing.
    private var progressView: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !service.snapshot.isPlaying)) { context in
            progressContent(at: context.date)
        }
    }

    private func progressContent(at date: Date) -> some View {
        let duration = service.snapshot.duration ?? 0
        let elapsed = service.snapshot.position(at: date) ?? 0
        let displayPosition = isSeeking ? seekPosition : elapsed
        return VStack(spacing: 2) {
            Slider(value: Binding(
                get: { displayPosition },
                set: { seekPosition = $0 }
            ), in: 0...max(duration, 1)) {
                Text(strings.seekLabel)
            } onEditingChanged: { editing in
                if editing {
                    seekResetWork?.cancel()
                    seekResetWork = nil
                    isSeeking = true
                } else {
                    service.seek(to: seekPosition)
                    // Clear after a timeout in case the elapsed update never matches.
                    let reset = DispatchWorkItem { isSeeking = false }
                    seekResetWork?.cancel()
                    seekResetWork = reset
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: reset)
                }
            }
            .disabled(!service.snapshotAcceptsSeek)
            .controlSize(.mini)
            .labelsHidden()

            HStack {
                Text(NowPlayingSnapshot.timeLabel(displayPosition))
                Spacer()
                Text(NowPlayingSnapshot.timeLabel(duration))
            }
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(.tertiary)
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 22) {
            if service.supportsPlaybackModes {
                shuffleButton
            }
            transportButton("backward.fill", action: service.previousTrack,
                            help: strings.previousLabel)
            playPauseButton
            transportButton("forward.fill", action: service.nextTrack,
                            help: strings.nextLabel)
            if service.supportsPlaybackModes {
                repeatButton
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Scriptable providers (Music, Spotify) expose shuffle; the button
    /// mirrors the snapshot state the service confirms after each toggle.
    private var shuffleButton: some View {
        Button {
            service.toggleShuffle()
        } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 34)
                .foregroundStyle(service.snapshot.isShuffleEnabled
                                 ? Color.accentColor : Color.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(strings.shuffleLabel)
        .accessibilityLabel(strings.shuffleLabel)
    }

    /// Music cycles off → all → one; Spotify only knows off ↔ all. The
    /// help text always names the state currently on screen.
    private var repeatButton: some View {
        Button {
            service.cycleRepeatMode()
        } label: {
            Image(systemName: service.snapshot.repeatMode.symbolName)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 34)
                .foregroundStyle(service.snapshot.repeatMode.isEnabled
                                 ? Color.accentColor : Color.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(repeatHelp)
        .accessibilityLabel(repeatHelp)
    }

    private var repeatHelp: String {
        switch service.snapshot.repeatMode {
        case .off: return strings.repeatOffLabel
        case .all: return strings.repeatAllLabel
        case .one: return strings.repeatOneLabel
        }
    }

    private var playPauseButton: some View {
        Button {
            service.togglePlayPause()
        } label: {
            Image(systemName: service.snapshot.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.space, modifiers: [])
        .help(service.snapshot.isPlaying ? strings.pauseLabel : strings.playLabel)
        .accessibilityLabel(service.snapshot.isPlaying ? strings.pauseLabel : strings.playLabel)
    }

    private func transportButton(_ symbol: String,
                                 action: @escaping () -> Void,
                                 help: String) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(strings.emptyState)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: - Hover cluster

    /// The controls that appear when the pointer rests on the card: mini
    /// toggle and detach in the popover, pin/size/close in the window.
    @ViewBuilder
    private var hoverCluster: some View {
        if isHovering {
            HStack(spacing: 4) {
                if cluster == .popover {
                    if !controller.isMini {
                        clusterButton(
                            systemName: "text.quote",
                            help: strings.lyricsTab,
                            isHighlighted: controller.detailsExpanded && controller.detailsTab == .lyrics
                        ) {
                            controller.toggleDetailsPane(tab: .lyrics)
                        }
                        clusterButton(
                            systemName: controller.detailsExpanded && controller.detailsTab == .credits
                                ? "info.circle.fill" : "info.circle",
                            help: strings.creditsTab,
                            isHighlighted: controller.detailsExpanded && controller.detailsTab == .credits
                        ) {
                            controller.toggleDetailsPane(tab: .credits)
                        }
                    }
                    clusterButton(
                        systemName: controller.isMini
                            ? "arrow.up.left.and.arrow.down.right"
                            : "arrow.down.right.and.arrow.up.left",
                        help: controller.isMini ? strings.regularModeLabel : strings.miniModeLabel
                    ) {
                        controller.toggleMini()
                    }
                    clusterButton(systemName: "macwindow", help: strings.detachLabel) {
                        controller.detachPopover()
                    }
                } else {
                    clusterButton(
                        systemName: controller.detachedOnTop ? "pin.fill" : "pin",
                        help: strings.alwaysOnTopLabel,
                        isHighlighted: controller.detachedOnTop
                    ) {
                        controller.detachedOnTop.toggle()
                    }
                    sizeMenu
                    clusterButton(systemName: "xmark", help: strings.closeLabel, shortcut: .escape) {
                        controller.closeDetached()
                    }
                }
            }
            .padding(6)
            .background(Capsule().fill(.thinMaterial))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
            .padding(8)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func clusterButton(systemName: String,
                               help: String,
                               isHighlighted: Bool = false,
                               shortcut: KeyEquivalent? = nil,
                               action: @escaping () -> Void) -> some View {
        let btn = Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .foregroundStyle(isHighlighted ? Color.accentColor : Color.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)

        if let shortcut {
            btn.keyboardShortcut(shortcut, modifiers: [])
        } else {
            btn
        }
    }

    private var sizeMenu: some View {
        Menu {
            Picker(strings.sizeLabel, selection: $controller.detachedSize) {
                Text(strings.sizeSmall).tag(NowPlayingPopupController.DetachedSize.small)
                Text(strings.sizeMedium).tag(NowPlayingPopupController.DetachedSize.medium)
                Text(strings.sizeLarge).tag(NowPlayingPopupController.DetachedSize.large)
            }
        } label: {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .foregroundStyle(Color.secondary)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(strings.sizeLabel)
        .accessibilityLabel(strings.sizeLabel)
    }

    // MARK: - Layout crossfade

    /// The regular↔mini morph crossfades the two layouts while the window
    /// frame driver runs: the outgoing layout leaves quickly, the incoming
    /// one arrives slightly delayed so the swap reads as one motion.
    private func crossfadeLayout(toMini: Bool) {
        // Generation guard: the delayed arrival/teardown blocks below cannot
        // be cancelled once queued; a quick double-toggle would otherwise
        // write stale opacity and unmount the wrong layout.
        crossfadeGeneration &+= 1
        let generation = crossfadeGeneration
        layoutTeardown?.cancel()
        let incoming: NowPlayingPopupLayout = toMini ? .mini : .regular
        let outgoing: NowPlayingPopupLayout = toMini ? .regular : .mini
        mountedLayouts.insert(incoming)
        if toMini {
            miniOpacity = 0
        } else {
            regularOpacity = 0
        }
        withAnimation(.easeOut(duration: 0.14)) {
            if outgoing == .regular {
                regularOpacity = 0
            } else {
                miniOpacity = 0
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard generation == crossfadeGeneration else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                if incoming == .mini {
                    miniOpacity = 1
                } else {
                    regularOpacity = 1
                }
            }
        }
        let teardown = DispatchWorkItem {
            guard generation == crossfadeGeneration else { return }
            mountedLayouts.remove(outgoing)
        }
        layoutTeardown = teardown
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: teardown)
    }

    // MARK: - Artwork animation

    /// A genuinely new cover (the service only bumps identity on real
    /// changes): the old cover crossfades out inside the backdrop while the
    /// new tile fades in with a slight scale and blur settle. Identical
    /// pixels — e.g. a popup reopened on the same track — never animate.
    private func transitionArtwork(from previousIdentity: String) {
        guard animateArtwork,
              service.artworkIdentity != previousIdentity else {
            settleArtworkInstantly()
            return
        }
        outgoingArtwork = displayedArtwork
        displayedArtwork = service.artworkImage

        guard service.artworkImage != nil || outgoingArtwork != nil else {
            settleArtworkInstantly()
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // Backdrop: a true double crossfade between the two covers.
        outgoingOpacity = outgoingArtwork != nil ? 1 : 0
        currentBackdropOpacity = 0
        backdropTeardown?.cancel()
        let backdropDuration: TimeInterval = reduceMotion ? 0.18 : 0.62
        withAnimation(.timingCurve(0.20, 0.78, 0.16, 1.0, duration: backdropDuration)) {
            outgoingOpacity = 0
            currentBackdropOpacity = 1
        }
        let teardown = DispatchWorkItem { outgoingArtwork = nil }
        backdropTeardown = teardown
        DispatchQueue.main.asyncAfter(deadline: .now() + backdropDuration + 0.05,
                                      execute: teardown)

        // Hero tile: fade-in reveal.
        guard service.artworkImage != nil else {
            settleReveal()
            return
        }
        revealOpacity = 0
        revealScale = reduceMotion ? 1 : 1.018
        revealBlur = reduceMotion ? 0 : 8
        let revealDuration: TimeInterval = reduceMotion ? 0.20 : 0.46
        withAnimation(.easeInOut(duration: revealDuration)) {
            revealOpacity = 1
            revealScale = 1
            revealBlur = 0
        }
    }

    /// No animation (setting off, or nothing to animate): snap to the
    /// current artwork with all animation state settled.
    private func settleArtworkInstantly() {
        backdropTeardown?.cancel()
        backdropTeardown = nil
        displayedArtwork = service.artworkImage
        outgoingArtwork = nil
        outgoingOpacity = 0
        currentBackdropOpacity = 1
        settleReveal()
    }

    private func settleReveal() {
        revealOpacity = 1
        revealScale = 1
        revealBlur = 0
    }
}

/// The two popup card layouts the popover morphs between.
enum NowPlayingPopupLayout: Hashable {
    case regular
    case mini
}

/// The expandable pane under the hero: a lyrics or credits page plus the
/// provider-aware search lane. Its height is whatever the expanded card
/// leaves under the transport row; the lyrics list scrolls inside.
private struct NowPlayingDetailsPane: View {
    let snapshot: NowPlayingSnapshot
    let strings: NowPlayingStrings
    let selectedTab: NowPlayingDetailsTab
    let onSelectTab: (NowPlayingDetailsTab) -> Void
    let lyricsState: NowPlayingLyricsPaneState
    let lyricsPayload: NowPlayingLyricsPayload?
    let onRetryLyrics: () -> Void

    @State private var searchText = ""
    @FocusState private var searchFocused: Bool

    private var searchProvider: NowPlayingProvider {
        NowPlayingSearch.resolvedProvider(snapshot: snapshot)
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 4) {
                tabChip(.lyrics, title: strings.lyricsTab)
                tabChip(.credits, title: strings.creditsTab)
                Spacer(minLength: 8)
                if selectedTab == .lyrics,
                   lyricsState == .available,
                   let payload = lyricsPayload {
                    Text(String(format: strings.sourceFormat, payload.sourceName))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            if selectedTab == .lyrics {
                lyricsContent
            } else {
                creditsContent
            }
            searchLane
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07))
        )
    }

    // MARK: - Tabs

    private func tabChip(_ tab: NowPlayingDetailsTab, title: String) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            onSelectTab(tab)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.16) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
    }

    // MARK: - Lyrics

    @ViewBuilder
    private var lyricsContent: some View {
        switch lyricsState {
        case .idle, .loading:
            statusRow(spinner: true, text: strings.lyricsLoading)
        case .available:
            if let payload = lyricsPayload {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(payload.lines.enumerated()), id: \.offset) { _, line in
                            Text(line.text)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                statusRow(spinner: false, text: strings.lyricsUnavailable)
            }
        case .unavailable:
            statusRow(spinner: false, text: strings.lyricsUnavailable)
        case .failed:
            VStack(spacing: 5) {
                Text(strings.lyricsFailed)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button(strings.retryLabel, action: onRetryLyrics)
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func statusRow(spinner: Bool, text: String) -> some View {
        HStack(spacing: 7) {
            if spinner {
                ProgressView()
                    .controlSize(.small)
            }
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Credits

    private var creditsPayload: NowPlayingCreditsPayload? {
        NowPlayingCreditsBuilder.build(title: snapshot.displayTitle,
                                       artist: snapshot.artist ?? "",
                                       albumArtist: snapshot.albumArtist,
                                       album: snapshot.album ?? "",
                                       composer: snapshot.composer,
                                       genre: snapshot.genre,
                                       year: snapshot.year,
                                       trackNumber: snapshot.trackNumber,
                                       sourceName: snapshot.appName ?? "")
    }

    @ViewBuilder
    private var creditsContent: some View {
        if let payload = creditsPayload, payload.hasContent {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(payload.sections.enumerated()), id: \.offset) { _, entry in
                        creditsSection(title: sectionTitle(entry.0), rows: entry.1)
                    }
                    Text(String(format: strings.sourceFormat, payload.sourceName))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            statusRow(spinner: false, text: strings.creditsUnavailable)
        }
    }

    private func creditsSection(title: String, rows: [NowPlayingCreditsRow]) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(creditsLabel(row.label))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 92, alignment: .leading)
                    Text(row.value)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func sectionTitle(_ section: NowPlayingCreditsSection) -> String {
        switch section {
        case .contributors: return strings.creditsContributors
        case .release: return strings.creditsRelease
        case .catalog: return strings.creditsCatalog
        }
    }

    private func creditsLabel(_ label: NowPlayingCreditsLabel) -> String {
        switch label {
        case .artist: return strings.creditsArtist
        case .albumArtist: return strings.creditsAlbumArtist
        case .composer: return strings.creditsComposer
        case .album: return strings.creditsAlbum
        case .genre: return strings.creditsGenre
        case .year: return strings.creditsYear
        case .trackNumber: return strings.creditsTrackNumber
        }
    }

    // MARK: - Search lane

    private var searchLane: some View {
        let placeholder: String
        let actionTitle: String
        switch searchProvider {
        case .spotify:
            placeholder = strings.searchSpotifyPlaceholder
            actionTitle = strings.searchOpenAction
        case .kaset:
            placeholder = strings.searchKasetPlaceholder
            actionTitle = strings.searchOpenAction
        case .tidal:
            placeholder = strings.searchTidalPlaceholder
            actionTitle = strings.searchOpenAction
        case .music, .auto:
            placeholder = strings.searchMusicPlaceholder
            actionTitle = strings.searchPlayAction
        }
        let hasQuery = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            TextField(placeholder, text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .focused($searchFocused)
                .onSubmit(runSearch)
            Button(action: runSearch) {
                Text(actionTitle)
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(!hasQuery)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(0.05)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06)))
    }

    private func runSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        NowPlayingSearch.run(query: query, provider: searchProvider)
        searchText = ""
        searchFocused = false
    }
}
