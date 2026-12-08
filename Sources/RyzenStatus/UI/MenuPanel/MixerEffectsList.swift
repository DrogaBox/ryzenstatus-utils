// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import SwiftUI

/// The effects under an app's row, in the order they run, each with a
/// checkbox to turn it on or off, and a menu to add more. They run before the
/// app's fader and pan.
struct MixerEffectsList: View {
    let app: MixerApp
    @ObservedObject private var effects = MixerEffects.shared
    @ObservedObject private var catalog = MixerEffectCatalog.shared
    @ObservedObject private var l10n = L10n.shared

    private var strings: MixerEffectsStrings { .localized(l10n.language) }
    private var arrangement: MixerFeatureStrings { FeatureStrings.mixer(l10n.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            let chain = effects.chains[MixerEffects.key(for: app)] ?? []
            ForEach(Array(chain.enumerated()), id: \.element.id) { index, slot in
                MixerEffectRow(slot: slot, app: app, strings: strings, arrangement: arrangement,
                               canMoveUp: index > 0, canMoveDown: index < chain.count - 1)
            }
            addMenu
        }
        .font(.system(size: 10.5))
        .onAppear {
            effects.load(app)
            catalog.load()
        }
    }

    private var addMenu: some View {
        Menu {
            if let manufacturers = catalog.manufacturers {
                if manufacturers.isEmpty {
                    Text(strings.noEffectsInstalled)
                }
                ForEach(manufacturers) { manufacturer in
                    Menu(manufacturer.name) {
                        ForEach(manufacturer.components, id: \.self) { component in
                            Button(component.name) { effects.add(component, to: app) }
                        }
                    }
                }
            } else {
                Text(strings.findingEffects)
            }
        } label: {
            Label(strings.addEffect, systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .accessibilityLabel("\(strings.addEffect): \(app.name)")
    }
}

private struct MixerEffectRow: View {
    @ObservedObject var slot: MixerEffectSlot
    let app: MixerApp
    let strings: MixerEffectsStrings
    let arrangement: MixerFeatureStrings
    let canMoveUp: Bool
    let canMoveDown: Bool

    private var effects: MixerEffects { .shared }
    private var title: String {
        slot.isAvailable ? slot.name : "\(slot.name) (\(strings.effectUnavailable))"
    }

    var body: some View {
        HStack(spacing: 6) {
            Toggle(isOn: Binding(get: { !slot.isBypassed },
                                 set: { effects.setBypassed(!$0, slot, in: app) })) {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(slot.isAvailable ? .primary : .secondary)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .disabled(!slot.isAvailable)
            .help(slot.manufacturer)
            .accessibilityLabel(title)
            Spacer(minLength: 4)

            if slot.isAvailable {
                Button {
                    effects.openWindow(for: slot, app: app)
                } label: {
                    Image(systemName: "macwindow")
                }
                .help(strings.showInterface)
                .accessibilityLabel("\(strings.showInterface): \(slot.name)")
            }
            Button {
                effects.remove(slot, from: app)
            } label: {
                Image(systemName: "minus.circle")
            }
            .help(strings.removeEffect)
            .accessibilityLabel("\(strings.removeEffect): \(slot.name)")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .contextMenu {
            if slot.isAvailable {
                Button(strings.showInterface) { effects.openWindow(for: slot, app: app) }
                Divider()
            }
            Button(arrangement.moveUp) { effects.move(slot, by: -1, in: app) }.disabled(!canMoveUp)
            Button(arrangement.moveDown) { effects.move(slot, by: 1, in: app) }.disabled(!canMoveDown)
            Divider()
            Button(strings.removeEffect) { effects.remove(slot, from: app) }
        }
        .accessibilityAction(named: Text(arrangement.moveUp)) { effects.move(slot, by: -1, in: app) }
        .accessibilityAction(named: Text(arrangement.moveDown)) { effects.move(slot, by: 1, in: app) }
    }
}
