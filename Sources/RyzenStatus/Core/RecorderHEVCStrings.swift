// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The switch that lets a Radeon encode recordings in HEVC.
struct RecorderHEVCStrings {
    let toggle: String
    let caption: String

    static func localized(_ language: AppLanguage) -> RecorderHEVCStrings {
        switch language {
        case .enUS: return .init(
            toggle: "Record in HEVC",
            caption: "Makes smaller files. H.264 is used where the graphics card cannot do it.")
        case .ptBR: return .init(
            toggle: "Gravar em HEVC",
            caption: "Gera arquivos menores. O H.264 é usado quando a placa de vídeo não consegue.")
        case .tr: return .init(
            toggle: "HEVC ile kaydet",
            caption: "Daha küçük dosyalar oluşturur. Ekran kartının yapamadığı durumlarda H.264 kullanılır.")
        case .ru: return .init(
            toggle: "Записывать в HEVC",
            caption: "Файлы получаются меньше. Если видеокарта не справляется, используется H.264.")
        case .es: return .init(
            toggle: "Grabar en HEVC",
            caption: "Los archivos ocupan menos. Se usa H.264 cuando la tarjeta gráfica no puede hacerlo.")
        case .de: return .init(
            toggle: "In HEVC aufnehmen",
            caption: "Erzeugt kleinere Dateien. Wo die Grafikkarte das nicht kann, wird H.264 verwendet.")
        case .fr: return .init(
            toggle: "Enregistrer en HEVC",
            caption: "Crée des fichiers plus petits. H.264 est utilisé quand la carte graphique ne peut pas le faire.")
        case .it: return .init(
            toggle: "Registra in HEVC",
            caption: "Crea file più piccoli. Quando la scheda grafica non può farlo, si usa H.264.")
        case .ja: return .init(
            toggle: "HEVCで録画",
            caption: "ファイルが小さくなります。グラフィックカードが対応できない場合はH.264を使います。")
        case .ko: return .init(
            toggle: "HEVC로 녹화",
            caption: "파일이 더 작아집니다. 그래픽 카드가 처리할 수 없으면 H.264를 사용합니다.")
        case .zhHans: return .init(
            toggle: "以 HEVC 录制",
            caption: "生成更小的文件。显卡无法处理时使用 H.264。")
        case .zhTW: return .init(
            toggle: "以 HEVC 錄製",
            caption: "產生較小的檔案。顯示卡無法處理時使用 H.264。")
        case .zhHK: return .init(
            toggle: "以 HEVC 錄製",
            caption: "產生較小的檔案。顯示卡無法處理時會使用 H.264。")
        case .sk: return .init(
            toggle: "Nahrávať v HEVC",
            caption: "Vytvára menšie súbory. Ak to grafická karta nedokáže, použije sa H.264.")
        case .uk: return .init(
            toggle: "Записувати у HEVC",
            caption: "Файли виходять меншими. Якщо відеокарта не може цього зробити, використовується H.264.")
        }
    }
}
