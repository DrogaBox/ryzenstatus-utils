// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The option that sets brightness and contrast in the monitor itself on a
/// Mac with a Radeon (`FramebufferDDC`).
struct MonitorControlStrings {
    let toggle: String
    let caption: String
    let contrast: String

    static func localized(_ language: AppLanguage) -> MonitorControlStrings {
        switch language {
        case .enUS: return .init(
            toggle: "Adjust the monitor itself",
            caption: "Changes the monitor's own brightness and contrast over DDC/CI instead of darkening the picture. DDC/CI may have to be on in the monitor's menu. A monitor that does not answer keeps the darkened picture.",
            contrast: "Contrast")
        case .ptBR: return .init(
            toggle: "Ajustar o próprio monitor",
            caption: "Muda o brilho e o contraste do próprio monitor por DDC/CI, em vez de escurecer a imagem. Talvez seja preciso ativar DDC/CI no menu do monitor. Um monitor que não responde continua com a imagem escurecida.",
            contrast: "Contraste")
        case .tr: return .init(
            toggle: "Monitörün kendisini ayarla",
            caption: "Görüntüyü karartmak yerine DDC/CI ile monitörün kendi parlaklığını ve kontrastını değiştirir. Monitörün menüsünde DDC/CI’nin açık olması gerekebilir. Yanıt vermeyen monitörde görüntü karartılmaya devam eder.",
            contrast: "Kontrast")
        case .ru: return .init(
            toggle: "Настраивать сам монитор",
            caption: "Меняет яркость и контрастность самого монитора через DDC/CI, а не затемняет изображение. Возможно, DDC/CI нужно включить в меню монитора. Если монитор не отвечает, изображение по-прежнему затемняется.",
            contrast: "Контрастность")
        case .es: return .init(
            toggle: "Ajustar el propio monitor",
            caption: "Cambia el brillo y el contraste del propio monitor por DDC/CI en lugar de oscurecer la imagen. Puede que haya que activar DDC/CI en el menú del monitor. Si un monitor no responde, se sigue oscureciendo la imagen.",
            contrast: "Contraste")
        case .de: return .init(
            toggle: "Monitor selbst einstellen",
            caption: "Ändert Helligkeit und Kontrast des Monitors über DDC/CI, statt das Bild abzudunkeln. DDC/CI muss eventuell im Menü des Monitors eingeschaltet werden. Antwortet ein Monitor nicht, wird weiterhin das Bild abgedunkelt.",
            contrast: "Kontrast")
        case .fr: return .init(
            toggle: "Régler le moniteur lui-même",
            caption: "Modifie la luminosité et le contraste du moniteur par DDC/CI au lieu d’assombrir l’image. Il faut parfois activer DDC/CI dans le menu du moniteur. Si un moniteur ne répond pas, l’image reste assombrie comme avant.",
            contrast: "Contraste")
        case .it: return .init(
            toggle: "Regola il monitor stesso",
            caption: "Cambia luminosità e contrasto del monitor tramite DDC/CI invece di scurire l’immagine. Potrebbe essere necessario attivare DDC/CI nel menu del monitor. Se un monitor non risponde, si continua a scurire l’immagine.",
            contrast: "Contrasto")
        case .ja: return .init(
            toggle: "モニタ本体を調整",
            caption: "画像を暗くする代わりに、DDC/CIでモニタ本体の明るさとコントラストを変えます。モニタのメニューでDDC/CIをオンにする必要がある場合があります。応答しないモニタでは、これまでどおり画像を暗くします。",
            contrast: "コントラスト")
        case .ko: return .init(
            toggle: "모니터 자체 조절",
            caption: "화면을 어둡게 하는 대신 DDC/CI로 모니터 자체의 밝기와 대비를 바꿉니다. 모니터 메뉴에서 DDC/CI를 켜야 할 수도 있습니다. 응답하지 않는 모니터는 지금처럼 화면을 어둡게 합니다.",
            contrast: "대비")
        case .zhHans: return .init(
            toggle: "调节显示器本身",
            caption: "通过 DDC/CI 更改显示器自身的亮度和对比度，而不是调暗画面。可能需要在显示器菜单中打开 DDC/CI。没有响应的显示器仍会调暗画面。",
            contrast: "对比度")
        case .zhTW: return .init(
            toggle: "調整顯示器本身",
            caption: "透過 DDC/CI 更改顯示器本身的亮度和對比，而不是調暗畫面。可能需要在顯示器選單中開啟 DDC/CI。沒有回應的顯示器仍會調暗畫面。",
            contrast: "對比")
        case .zhHK: return .init(
            toggle: "調校顯示器本身",
            caption: "透過 DDC/CI 更改顯示器本身的亮度和對比度，而不是調暗畫面。可能需要在顯示器選單中開啟 DDC/CI。沒有回應的顯示器仍會調暗畫面。",
            contrast: "對比度")
        case .sk: return .init(
            toggle: "Nastavovať samotný monitor",
            caption: "Mení jas a kontrast samotného monitora cez DDC/CI namiesto stmavenia obrazu. Možno bude treba zapnúť DDC/CI v ponuke monitora. Ak monitor neodpovie, obraz sa naďalej stmavuje.",
            contrast: "Kontrast")
        case .uk: return .init(
            toggle: "Налаштовувати сам монітор",
            caption: "Змінює яскравість і контрастність самого монітора через DDC/CI, а не затемнює зображення. Можливо, DDC/CI потрібно ввімкнути в меню монітора. Якщо монітор не відповідає, зображення й далі затемнюється.",
            contrast: "Контрастність")
        }
    }
}
