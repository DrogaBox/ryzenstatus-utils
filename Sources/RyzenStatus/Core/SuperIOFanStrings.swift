// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

extension FeatureStrings {
    /// Shown when the kext refuses a fan write because the board's Super I/O
    /// chip is read-only there (the NCT6687D on MSI boards, kext 3.44.0).
    static func superIOFanReadOnly(_ language: AppLanguage) -> String {
        switch language {
        case .enUS: return "This board’s fan chip can be read but not controlled yet. Its fans stay under BIOS control."
        case .ptBR: return "O chip de ventoinhas desta placa pode ser lido, mas ainda não controlado. As ventoinhas continuam sob controle do BIOS."
        case .tr: return "Bu kartın fan çipi okunabiliyor ancak henüz kontrol edilemiyor. Fanlar BIOS denetiminde kalır."
        case .ru: return "Чип вентиляторов этой платы можно читать, но пока нельзя управлять им. Вентиляторы остаются под управлением BIOS."
        case .es: return "El chip de ventiladores de esta placa se puede leer, pero todavía no controlar. Los ventiladores siguen bajo control del BIOS."
        case .sk: return "Čip ventilátorov tejto dosky sa dá čítať, ale zatiaľ nie ovládať. Ventilátory zostávajú pod správou BIOS-u."
        case .de: return "Der Lüfterchip dieses Boards lässt sich auslesen, aber noch nicht steuern. Die Lüfter bleiben unter BIOS-Kontrolle."
        case .fr: return "La puce des ventilateurs de cette carte peut être lue, mais pas encore pilotée. Les ventilateurs restent sous le contrôle du BIOS."
        case .it: return "Il chip delle ventole di questa scheda si può leggere ma non ancora controllare. Le ventole restano sotto il controllo del BIOS."
        case .ja: return "このマザーボードのファンチップは読み取りのみ可能で、まだ制御できません。ファンは BIOS の制御のままです。"
        case .ko: return "이 보드의 팬 칩은 읽을 수는 있지만 아직 제어할 수 없습니다. 팬은 BIOS 제어 상태로 유지됩니다."
        case .zhHans: return "此主板的风扇芯片可以读取，但暂时无法控制。风扇仍由 BIOS 控制。"
        case .zhTW, .zhHK: return "此主機板的風扇晶片可以讀取，但暫時無法控制。風扇仍由 BIOS 控制。"
        case .uk: return "Чип вентиляторів цієї плати можна читати, але поки що не можна ним керувати. Вентилятори залишаються під керуванням BIOS."
        }
    }
}
