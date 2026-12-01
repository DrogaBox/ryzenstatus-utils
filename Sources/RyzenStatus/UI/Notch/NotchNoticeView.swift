// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// Feedback keeps the central camera area clear on physical and simulated notches.
struct NotchNoticeView: View {
    let notice: NotchNotice
    let geometry: NotchGeometry
    var hidesMascot = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var wings: NotchNoticeWings { notice.wings(in: geometry) }
    private var tint: Color {
        switch notice.event {
        // A warning reads as one in any agent's color; other AI notices wear it.
        case .agents: return notice.symbol.hasPrefix("exclamationmark") ? .orange : notice.agent?.tint ?? .white
        case .timer: return .orange
        default: return .white
        }
    }
    private var textTint: Color { notice.event == .timer ? .orange : .white }
    private var companionReaction: NotchMascotReaction? {
        NotchMascotSupport.isEnabled() ? notice.mascot : nil
    }

    var body: some View {
        HStack(spacing: 0) {
            leading
                .padding(.leading, notice.inset(wing: wings.leading))
                .padding(.trailing, notice.cameraGap)
                .frame(width: wings.leading, height: geometry.stripHeight)
                .clipped()
            Color.clear.frame(width: geometry.noticeCameraGap)
            trailing
                .padding(.trailing, notice.inset(wing: wings.trailing))
                .padding(.leading, notice.cameraGap)
                .frame(width: wings.trailing, height: geometry.stripHeight)
                .clipped()
        }
        .foregroundStyle(.white)
        .frame(height: geometry.stripHeight)
        // A new song's notice answers a swipe that skips it, as the strip it covers does.
        .modifier(NotchMusicSwipeFeedback(enabled: notice.event == .track))
        .offset(x: (wings.trailing - wings.leading) / 2)
        .animation(reduceMotion ? nil : .spring(duration: NotchMotion.steadyWidth.duration, bounce: 0),
                   value: notice.preferredWings)
        .transaction { $0.disablesAnimations = false }
        .id(notice.event)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(notice.accessibilityText)
    }

    @ViewBuilder private var leading: some View {
        if let content = notice.notification {
            HStack(spacing: NotchNotificationBannerLayout.spacing) {
                NotchNotificationAppIcon(app: content.app, size: min(NotchNotificationBannerLayout.iconSize, geometry.stripHeight - 4))
                Text(content.compactTitle)
                    .font(Font(NotchNotificationBannerLayout.titleFont as CTFont))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(spacing: 8) {
                Group {
                    if let reaction = companionReaction {
                        let size = NotchMascotSupport.noticeSize
                        NotchMascotView(look: NotchMascotSupport.look(), mood: NotchService.shared.mascotRestingMood,
                                        size: size, reaction: NotchMascotSupport.reacts() ? reaction : nil, facesOnly: true)
                            .frame(width: size, height: size)
                            .offset(y: 0.5)
                            .id("\(notice.event)|\(notice.title)|\(notice.detail)|\(reaction.rawValue)")
                            .transition(.identity)
                            .opacity(hidesMascot ? 0 : 1)
                            .animation(nil, value: hidesMascot)
                    } else if notice.event == .agents, let agent = notice.agent, notice.symbol == agent.symbol {
                        // A notice about the agent itself wears its mark; a
                        // warning keeps a symbol that says what happened.
                        NotchAgentMark(provider: agent, size: 13)
                    } else if notice.event == .track {
                        NotchTrackArtwork(size: min(18, geometry.stripHeight - 6))
                    } else {
                        Image(systemName: notice.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(tint)
                    }
                }
                .frame(width: 18)
                if notice.event == .track {
                    NotchTrackText(text: notice.title,
                                   width: wings.leading - notice.inset(wing: wings.leading) - notice.cameraGap - 26,
                                   alignment: .leading, monospacedDigits: true)
                        .id(notice.clickTarget)
                } else if notice.level != nil {
                    // A level changes many times a second while a key is held.
                    RollingDigitsText(notice.detail, style: RollingDigitsStyle(size: 11, weight: .medium),
                                      color: textTint, duration: 0.14)
                } else {
                    Text(notice.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(textTint)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .contentTransition(.numericText())
                }
            }
            // A level's mark keeps its place while a shorter reading leaves
            // room it holds for the widest.
            .frame(maxWidth: .infinity, alignment: notice.readsFromEnds || notice.level != nil ? .leading : .trailing)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: notice.detail)
            .transaction { $0.disablesAnimations = false }
        }
    }

    @ViewBuilder private var trailing: some View {
        if let content = notice.notification {
            Text(content.compactDetail)
                .font(Font(NotchNotificationBannerLayout.messageFont as CTFont))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(NotchNotificationBannerLayout.messageLines(stripHeight: geometry.stripHeight))
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else if let level = notice.level {
            NotchMeter(value: level, height: 5, tint: tint)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: level)
                .transaction { $0.disablesAnimations = false }
        } else if notice.event == .track {
            NotchTrackText(text: notice.detail,
                           width: wings.trailing - notice.inset(wing: wings.trailing) - notice.cameraGap,
                           alignment: .trailing)
                .foregroundStyle(textTint.opacity(0.8))
                .id(notice.clickTarget)
        } else {
            Text(notice.detail)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(textTint.opacity(0.8))
                .lineLimit(1)
                .truncationMode(notice.event == .accessory ? .middle : .tail)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// A new track scrolls once inside its allotted space without extending the notice's lifetime.
private struct NotchTrackText: View {
    let text: String
    let width: CGFloat
    let alignment: Alignment
    var monospacedDigits = false
    @State private var began = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var font: NSFont {
        monospacedDigits ? .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            : .systemFont(ofSize: 11, weight: .medium)
    }

    private func measured(_ value: String) -> CGFloat {
        (value as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    var body: some View {
        let available = max(0, width)
        let travel = max(0, measured(text) - available)
        Group {
            if travel > 0, !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let moved = min(travel, max(0, context.date.timeIntervalSince(began)) * 24)
                    let hasMore = moved < travel
                    HStack(spacing: 0) {
                        Text(text).lineLimit(1).fixedSize()
                            .offset(x: -moved)
                            .frame(width: max(0, available - (hasMore ? measured("…") : 0)), alignment: .leading)
                            .clipped()
                        if hasMore { Text("…").fixedSize() }
                    }
                }
            } else {
                Text(text).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(Font(font as CTFont))
        .frame(width: available, alignment: alignment)
        .clipped()
        .onAppear { began = Date() }
        .onChange(of: text) { _, _ in began = Date() }
    }
}

/// The new song's cover, read as it arrives: it often lands after the title.
private struct NotchTrackArtwork: View {
    @ObservedObject private var music = NowPlayingService.shared
    let size: CGFloat

    var body: some View { NotchArtwork(image: music.artworkImage, size: size, source: music.playback?.track) }
}

struct NotchExpandedLevelView: View {
    let notice: NotchNotice

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.symbol)
                .frame(width: 18)
            NotchMeter(value: notice.level ?? 0, height: 5, tint: .white)
                .frame(maxWidth: 96)
            Text(notice.detail)
                .monospacedDigit()
                .fixedSize()
        }
        .font(.system(size: 11, weight: .medium))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(notice.accessibilityText)
    }
}
