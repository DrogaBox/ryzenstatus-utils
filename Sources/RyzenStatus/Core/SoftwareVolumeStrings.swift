// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The option that gives monitors and TVs a volume (`SoftwareOutputVolume`).
struct SoftwareVolumeStrings {
    let toggle: String
    let caption: String

    static func localized(_ language: AppLanguage) -> SoftwareVolumeStrings {
        switch language {
        case .enUS: return .init(
            toggle: "Volume for HDMI and DisplayPort",
            caption: "Gives a volume slider and working volume keys to monitors and TVs that macOS always plays at full level. When RyzenStatus quits, they go back to full level.")
        case .ptBR: return .init(
            toggle: "Volume para HDMI e DisplayPort",
            caption: "Dá controle de volume e teclas de volume a monitores e TVs que o macOS sempre toca no nível máximo. Quando o RyzenStatus é encerrado, eles voltam ao nível máximo.")
        case .tr: return .init(
            toggle: "HDMI ve DisplayPort için ses düzeyi",
            caption: "macOS’in her zaman tam seste çaldığı monitör ve TV’lere ses sürgüsü ve çalışan ses tuşları ekler. RyzenStatus kapanınca yeniden tam sese dönerler.")
        case .ru: return .init(
            toggle: "Громкость для HDMI и DisplayPort",
            caption: "Добавляет регулятор и рабочие клавиши громкости мониторам и телевизорам, которые macOS всегда воспроизводит на полной громкости. После выхода из RyzenStatus полная громкость возвращается.")
        case .es: return .init(
            toggle: "Volumen para HDMI y DisplayPort",
            caption: "Da control de volumen y teclas de volumen a los monitores y televisores que macOS siempre reproduce al máximo. Al salir de RyzenStatus, vuelven al máximo.")
        case .de: return .init(
            toggle: "Lautstärke für HDMI und DisplayPort",
            caption: "Gibt Monitoren und Fernsehern, die macOS immer in voller Lautstärke abspielt, einen Regler und funktionierende Lautstärketasten. Nach dem Beenden von RyzenStatus spielen sie wieder in voller Lautstärke.")
        case .fr: return .init(
            toggle: "Volume pour HDMI et DisplayPort",
            caption: "Donne un curseur et des touches de volume aux moniteurs et téléviseurs que macOS joue toujours au niveau maximal. Quand RyzenStatus est quitté, ils y reviennent.")
        case .it: return .init(
            toggle: "Volume per HDMI e DisplayPort",
            caption: "Dà un cursore e i tasti del volume ai monitor e alle TV che macOS riproduce sempre al massimo. Quando esci da RyzenStatus, tornano al massimo.")
        case .ja: return .init(
            toggle: "HDMIとDisplayPortの音量",
            caption: "macOSが常に最大音量で再生するモニタやテレビで、音量スライダと音量キーを使えるようにします。RyzenStatusを終了すると最大音量に戻ります。")
        case .ko: return .init(
            toggle: "HDMI 및 DisplayPort 음량",
            caption: "macOS가 항상 최대 음량으로 재생하는 모니터와 TV에서 음량 슬라이더와 음량 키를 사용할 수 있게 합니다. RyzenStatus를 종료하면 최대 음량으로 돌아갑니다.")
        case .zhHans: return .init(
            toggle: "HDMI 和 DisplayPort 音量",
            caption: "为 macOS 始终以最大音量播放的显示器和电视提供音量滑块和可用的音量键。退出 RyzenStatus 后会恢复为最大音量。")
        case .zhTW: return .init(
            toggle: "HDMI 與 DisplayPort 音量",
            caption: "為 macOS 一律以最大音量播放的顯示器和電視提供音量滑桿與可用的音量鍵。結束 RyzenStatus 後會恢復為最大音量。")
        case .zhHK: return .init(
            toggle: "HDMI 與 DisplayPort 音量",
            caption: "為 macOS 一律以最大音量播放的顯示器和電視提供音量滑桿與可用的音量鍵。結束 RyzenStatus 後會回復至最大音量。")
        case .sk: return .init(
            toggle: "Hlasitosť pre HDMI a DisplayPort",
            caption: "Monitorom a televízorom, ktoré macOS vždy prehráva naplno, pridá posuvník a funkčné klávesy hlasitosti. Po ukončení RyzenStatusu sa vrátia na plnú hlasitosť.")
        case .uk: return .init(
            toggle: "Гучність для HDMI і DisplayPort",
            caption: "Додає повзунок і робочі клавіші гучності моніторам і телевізорам, які macOS завжди відтворює на повній гучності. Після виходу з RyzenStatus повна гучність повертається.")
        }
    }
}
