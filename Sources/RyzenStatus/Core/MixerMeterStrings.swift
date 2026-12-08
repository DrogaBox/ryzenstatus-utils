// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

/// The mixer's level meters' labels.
struct MixerMeterStrings {
    let showLevelMeters: String
    /// The setting's help tag.
    let levelMetersHelp: String

    static func localized(_ language: AppLanguage) -> MixerMeterStrings {
        switch language {
        case .enUS: return .init(showLevelMeters: "Show level meters",
                                 levelMetersHelp: "A meter under each playing app and the output, while the mixer is on screen.")
        case .ptBR: return .init(showLevelMeters: "Mostrar medidores de nível",
                                 levelMetersHelp: "Um medidor sob cada app tocando e sob a saída, enquanto o mixer está na tela.")
        case .tr: return .init(showLevelMeters: "Seviye göstergelerini göster",
                               levelMetersHelp: "Mikser ekrandayken çalan her uygulamanın ve çıkışın altında bir gösterge.")
        case .ru: return .init(showLevelMeters: "Показывать индикаторы уровня",
                               levelMetersHelp: "Индикатор под каждым играющим приложением и выходом, пока микшер на экране.")
        case .es: return .init(showLevelMeters: "Mostrar medidores de nivel",
                               levelMetersHelp: "Un medidor bajo cada app que suena y bajo la salida, mientras el mezclador está en pantalla.")
        case .de: return .init(showLevelMeters: "Pegelanzeigen einblenden",
                               levelMetersHelp: "Eine Anzeige unter jeder spielenden App und der Ausgabe, solange der Mixer zu sehen ist.")
        case .fr: return .init(showLevelMeters: "Afficher les indicateurs de niveau",
                               levelMetersHelp: "Un indicateur sous chaque app qui joue et sous la sortie, tant que le mixeur est à l’écran.")
        case .it: return .init(showLevelMeters: "Mostra indicatori di livello",
                               levelMetersHelp: "Un indicatore sotto ogni app in riproduzione e sotto l’uscita, mentre il mixer è sullo schermo.")
        case .ja: return .init(showLevelMeters: "レベルメーターを表示",
                               levelMetersHelp: "ミキサーの表示中、再生中の各アプリと出力の下にメーターを表示します。")
        case .ko: return .init(showLevelMeters: "레벨 미터 보기",
                               levelMetersHelp: "믹서가 화면에 있는 동안 재생 중인 각 앱과 출력 아래에 미터를 표시합니다.")
        case .zhHans: return .init(showLevelMeters: "显示电平表",
                                   levelMetersHelp: "混音器显示时，在每个正在播放的 App 和输出下方显示电平表。")
        case .zhTW: return .init(showLevelMeters: "顯示音量表",
                                 levelMetersHelp: "混音器顯示時，在每個正在播放的 App 與輸出下方顯示音量表。")
        case .zhHK: return .init(showLevelMeters: "顯示音量表",
                                 levelMetersHelp: "混音器顯示時，在每個正在播放的 App 與輸出下方顯示音量表。")
        case .sk: return .init(showLevelMeters: "Zobraziť indikátory úrovne",
                               levelMetersHelp: "Indikátor pod každou hrajúcou aplikáciou a výstupom, kým je mixér na obrazovke.")
        case .uk: return .init(showLevelMeters: "Показувати індикатори рівня",
                               levelMetersHelp: "Індикатор під кожною програмою, що грає, і під виходом, поки мікшер на екрані.")
        }
    }
}
