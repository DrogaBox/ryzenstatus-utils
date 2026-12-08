// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

/// The mixer's level meters' labels.
struct MixerMeterStrings {
    let showLevelMeters: String
    /// The setting's help tag.
    let levelMetersHelp: String
    /// The help tag and VoiceOver label of the output's decibel readout.
    let outputLevel: String

    static func localized(_ language: AppLanguage) -> MixerMeterStrings {
        switch language {
        case .enUS: return .init(showLevelMeters: "Show level meters",
                                 levelMetersHelp: "A meter under each playing app and the output, while the mixer is on screen.",
                                 outputLevel: "Output volume in decibels")
        case .ptBR: return .init(showLevelMeters: "Mostrar medidores de nível",
                                 levelMetersHelp: "Um medidor sob cada app tocando e sob a saída, enquanto o mixer está na tela.",
                                 outputLevel: "Volume da saída em decibéis")
        case .tr: return .init(showLevelMeters: "Seviye göstergelerini göster",
                               levelMetersHelp: "Mikser ekrandayken çalan her uygulamanın ve çıkışın altında bir gösterge.",
                                 outputLevel: "Desibel cinsinden çıkış ses düzeyi")
        case .ru: return .init(showLevelMeters: "Показывать индикаторы уровня",
                               levelMetersHelp: "Индикатор под каждым играющим приложением и выходом, пока микшер на экране.",
                                 outputLevel: "Громкость выхода в децибелах")
        case .es: return .init(showLevelMeters: "Mostrar medidores de nivel",
                               levelMetersHelp: "Un medidor bajo cada app que suena y bajo la salida, mientras el mezclador está en pantalla.",
                                 outputLevel: "Volumen de la salida en decibelios")
        case .de: return .init(showLevelMeters: "Pegelanzeigen einblenden",
                               levelMetersHelp: "Eine Anzeige unter jeder spielenden App und der Ausgabe, solange der Mixer zu sehen ist.",
                                 outputLevel: "Ausgabelautstärke in Dezibel")
        case .fr: return .init(showLevelMeters: "Afficher les indicateurs de niveau",
                               levelMetersHelp: "Un indicateur sous chaque app qui joue et sous la sortie, tant que le mixeur est à l’écran.",
                                 outputLevel: "Volume de la sortie en décibels")
        case .it: return .init(showLevelMeters: "Mostra indicatori di livello",
                               levelMetersHelp: "Un indicatore sotto ogni app in riproduzione e sotto l’uscita, mentre il mixer è sullo schermo.",
                                 outputLevel: "Volume dell’uscita in decibel")
        case .ja: return .init(showLevelMeters: "レベルメーターを表示",
                               levelMetersHelp: "ミキサーの表示中、再生中の各アプリと出力の下にメーターを表示します。",
                                 outputLevel: "出力音量（デシベル）")
        case .ko: return .init(showLevelMeters: "레벨 미터 보기",
                               levelMetersHelp: "믹서가 화면에 있는 동안 재생 중인 각 앱과 출력 아래에 미터를 표시합니다.",
                                 outputLevel: "출력 음량(데시벨)")
        case .zhHans: return .init(showLevelMeters: "显示电平表",
                                   levelMetersHelp: "混音器显示时，在每个正在播放的 App 和输出下方显示电平表。",
                                 outputLevel: "输出音量（分贝）")
        case .zhTW: return .init(showLevelMeters: "顯示音量表",
                                 levelMetersHelp: "混音器顯示時，在每個正在播放的 App 與輸出下方顯示音量表。",
                                 outputLevel: "輸出音量（分貝）")
        case .zhHK: return .init(showLevelMeters: "顯示音量表",
                                 levelMetersHelp: "混音器顯示時，在每個正在播放的 App 與輸出下方顯示音量表。",
                                 outputLevel: "輸出音量（分貝）")
        case .sk: return .init(showLevelMeters: "Zobraziť indikátory úrovne",
                               levelMetersHelp: "Indikátor pod každou hrajúcou aplikáciou a výstupom, kým je mixér na obrazovke.",
                                 outputLevel: "Hlasitosť výstupu v decibeloch")
        case .uk: return .init(showLevelMeters: "Показувати індикатори рівня",
                               levelMetersHelp: "Індикатор під кожною програмою, що грає, і під виходом, поки мікшер на екрані.",
                                 outputLevel: "Гучність виходу в децибелах")
        }
    }
}
