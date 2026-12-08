// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The per-app pan control's labels.
struct MixerPanStrings {
    /// The control's name, for VoiceOver and its help tag.
    let pan: String
    let centre: String
    /// "L %d" / "R %d": how far to one side, 1…100.
    let leftFormat: String
    let rightFormat: String
    /// Added to the help tag: how to bring the pan back to the middle.
    let resetHint: String

    /// −100 (left) … 0 … 100 (right) as the control reads it out.
    func reading(_ value: Int) -> String {
        if value == 0 { return centre }
        return String(format: value < 0 ? leftFormat : rightFormat, abs(value))
    }

    static func localized(_ language: AppLanguage) -> MixerPanStrings {
        switch language {
        case .enUS: return .init(pan: "Pan", centre: "Centre", leftFormat: "L %d", rightFormat: "R %d",
                                 resetHint: "Double-click to centre.")
        case .ptBR: return .init(pan: "Pan", centre: "Centro", leftFormat: "E %d", rightFormat: "D %d",
                                 resetHint: "Clique duas vezes para centralizar.")
        case .tr: return .init(pan: "Pan", centre: "Orta", leftFormat: "Sol %d", rightFormat: "Sağ %d",
                               resetHint: "Ortalamak için çift tıklayın.")
        case .ru: return .init(pan: "Панорама", centre: "Центр", leftFormat: "Л %d", rightFormat: "П %d",
                               resetHint: "Дважды щёлкните, чтобы вернуть в центр.")
        case .es: return .init(pan: "Panorama", centre: "Centro", leftFormat: "I %d", rightFormat: "D %d",
                               resetHint: "Haz doble clic para centrar.")
        case .de: return .init(pan: "Panorama", centre: "Mitte", leftFormat: "L %d", rightFormat: "R %d",
                               resetHint: "Doppelklicken, um zu zentrieren.")
        case .fr: return .init(pan: "Panoramique", centre: "Centre", leftFormat: "G %d", rightFormat: "D %d",
                               resetHint: "Double-cliquez pour centrer.")
        case .it: return .init(pan: "Pan", centre: "Centro", leftFormat: "S %d", rightFormat: "D %d",
                               resetHint: "Fai doppio clic per centrare.")
        case .ja: return .init(pan: "パン", centre: "センター", leftFormat: "L %d", rightFormat: "R %d",
                               resetHint: "ダブルクリックで中央に戻します。")
        case .ko: return .init(pan: "팬", centre: "가운데", leftFormat: "L %d", rightFormat: "R %d",
                               resetHint: "두 번 클릭하면 가운데로 돌아갑니다.")
        case .zhHans: return .init(pan: "声像", centre: "居中", leftFormat: "左 %d", rightFormat: "右 %d",
                                   resetHint: "连按两次以居中。")
        case .zhTW: return .init(pan: "聲像", centre: "置中", leftFormat: "左 %d", rightFormat: "右 %d",
                                 resetHint: "按兩下以置中。")
        case .zhHK: return .init(pan: "聲像", centre: "置中", leftFormat: "左 %d", rightFormat: "右 %d",
                                 resetHint: "按兩下以置中。")
        case .sk: return .init(pan: "Panoráma", centre: "Stred", leftFormat: "Ľ %d", rightFormat: "P %d",
                               resetHint: "Dvojitým kliknutím vycentrujete.")
        case .uk: return .init(pan: "Панорама", centre: "Центр", leftFormat: "Л %d", rightFormat: "П %d",
                               resetHint: "Двічі клацніть, щоб повернути в центр.")
        }
    }
}
