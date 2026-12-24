// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The option that sets brightness and contrast in the monitor itself on a
/// Mac with a Radeon (`FramebufferDDC`).
struct MonitorControlStrings {
    let toggle: String
    let caption: String
    let contrast: String
    /// Under each display in Settings: what its brightness slider moves.
    let movesLight: String
    let darkensPicture: String
    let movesLightThenDarkens: String

    /// What the slider of this display does now, or nil while it has none.
    /// `darkensFurther`: the choice that goes on below the lowest light.
    func slider(of display: BrightnessDisplay, darkensFurther: Bool) -> String? {
        guard display.isActive else { return nil }
        switch display.method {
        case nil: return nil
        case .software: return darkensPicture
        case .system: return movesLight
        case .ddc: return darkensFurther ? movesLightThenDarkens : movesLight
        }
    }

    static func localized(_ language: AppLanguage) -> MonitorControlStrings {
        switch language {
        case .enUS: return .init(
            toggle: "Adjust the monitor itself",
            caption: "Changes the monitor's own brightness and contrast over DDC/CI instead of darkening the picture. DDC/CI may have to be on in the monitor's menu. A monitor that does not answer keeps the darkened picture.",
            contrast: "Contrast",
            movesLight: "Moves the display's own light.",
            darkensPicture: "Darkens the picture; the display's own light stays the same.",
            movesLightThenDarkens: "Moves the display's own light, then darkens the picture.")
        case .ptBR: return .init(
            toggle: "Ajustar o próprio monitor",
            caption: "Muda o brilho e o contraste do próprio monitor por DDC/CI, em vez de escurecer a imagem. Talvez seja preciso ativar DDC/CI no menu do monitor. Um monitor que não responde continua com a imagem escurecida.",
            contrast: "Contraste",
            movesLight: "Ajusta a luz da própria tela.",
            darkensPicture: "Escurece a imagem; a luz da tela não muda.",
            movesLightThenDarkens: "Ajusta a luz da própria tela e depois escurece a imagem.")
        case .tr: return .init(
            toggle: "Monitörün kendisini ayarla",
            caption: "Görüntüyü karartmak yerine DDC/CI ile monitörün kendi parlaklığını ve kontrastını değiştirir. Monitörün menüsünde DDC/CI’nin açık olması gerekebilir. Yanıt vermeyen monitörde görüntü karartılmaya devam eder.",
            contrast: "Kontrast",
            movesLight: "Ekranın kendi ışığını ayarlar.",
            darkensPicture: "Görüntüyü karartır; ekranın ışığı aynı kalır.",
            movesLightThenDarkens: "Önce ekranın kendi ışığını kısar, sonra görüntüyü karartır.")
        case .ru: return .init(
            toggle: "Настраивать сам монитор",
            caption: "Меняет яркость и контрастность самого монитора через DDC/CI, а не затемняет изображение. Возможно, DDC/CI нужно включить в меню монитора. Если монитор не отвечает, изображение по-прежнему затемняется.",
            contrast: "Контрастность",
            movesLight: "Меняет подсветку самого экрана.",
            darkensPicture: "Затемняет изображение, подсветка экрана не меняется.",
            movesLightThenDarkens: "Меняет подсветку самого экрана, затем затемняет изображение.")
        case .es: return .init(
            toggle: "Ajustar el propio monitor",
            caption: "Cambia el brillo y el contraste del propio monitor por DDC/CI en lugar de oscurecer la imagen. Puede que haya que activar DDC/CI en el menú del monitor. Si un monitor no responde, se sigue oscureciendo la imagen.",
            contrast: "Contraste",
            movesLight: "Ajusta la luz de la propia pantalla.",
            darkensPicture: "Oscurece la imagen; la luz de la pantalla no cambia.",
            movesLightThenDarkens: "Ajusta la luz de la propia pantalla y después oscurece la imagen.")
        case .de: return .init(
            toggle: "Monitor selbst einstellen",
            caption: "Ändert Helligkeit und Kontrast des Monitors über DDC/CI, statt das Bild abzudunkeln. DDC/CI muss eventuell im Menü des Monitors eingeschaltet werden. Antwortet ein Monitor nicht, wird weiterhin das Bild abgedunkelt.",
            contrast: "Kontrast",
            movesLight: "Regelt das Licht des Bildschirms selbst.",
            darkensPicture: "Dunkelt das Bild ab; das Licht des Bildschirms bleibt gleich.",
            movesLightThenDarkens: "Regelt das Licht des Bildschirms selbst und dunkelt danach das Bild ab.")
        case .fr: return .init(
            toggle: "Régler le moniteur lui-même",
            caption: "Modifie la luminosité et le contraste du moniteur par DDC/CI au lieu d’assombrir l’image. Il faut parfois activer DDC/CI dans le menu du moniteur. Si un moniteur ne répond pas, l’image reste assombrie comme avant.",
            contrast: "Contraste",
            movesLight: "Règle la lumière de l’écran lui-même.",
            darkensPicture: "Assombrit l’image ; la lumière de l’écran ne change pas.",
            movesLightThenDarkens: "Règle la lumière de l’écran lui-même, puis assombrit l’image.")
        case .it: return .init(
            toggle: "Regola il monitor stesso",
            caption: "Cambia luminosità e contrasto del monitor tramite DDC/CI invece di scurire l’immagine. Potrebbe essere necessario attivare DDC/CI nel menu del monitor. Se un monitor non risponde, si continua a scurire l’immagine.",
            contrast: "Contrasto",
            movesLight: "Regola la luce dello schermo stesso.",
            darkensPicture: "Scurisce l’immagine; la luce dello schermo non cambia.",
            movesLightThenDarkens: "Regola la luce dello schermo stesso, poi scurisce l’immagine.")
        case .ja: return .init(
            toggle: "モニタ本体を調整",
            caption: "画像を暗くする代わりに、DDC/CIでモニタ本体の明るさとコントラストを変えます。モニタのメニューでDDC/CIをオンにする必要がある場合があります。応答しないモニタでは、これまでどおり画像を暗くします。",
            contrast: "コントラスト",
            movesLight: "ディスプレイ本体の明るさを変えます。",
            darkensPicture: "画像を暗くします。ディスプレイ本体の明るさは変わりません。",
            movesLightThenDarkens: "ディスプレイ本体の明るさを変え、その先は画像を暗くします。")
        case .ko: return .init(
            toggle: "모니터 자체 조절",
            caption: "화면을 어둡게 하는 대신 DDC/CI로 모니터 자체의 밝기와 대비를 바꿉니다. 모니터 메뉴에서 DDC/CI를 켜야 할 수도 있습니다. 응답하지 않는 모니터는 지금처럼 화면을 어둡게 합니다.",
            contrast: "대비",
            movesLight: "디스플레이 자체의 밝기를 바꿉니다.",
            darkensPicture: "화면 이미지를 어둡게 합니다. 디스플레이 자체의 밝기는 그대로입니다.",
            movesLightThenDarkens: "디스플레이 자체의 밝기를 바꾼 다음 화면 이미지를 어둡게 합니다.")
        case .zhHans: return .init(
            toggle: "调节显示器本身",
            caption: "通过 DDC/CI 更改显示器自身的亮度和对比度，而不是调暗画面。可能需要在显示器菜单中打开 DDC/CI。没有响应的显示器仍会调暗画面。",
            contrast: "对比度",
            movesLight: "调节显示器自身的亮度。",
            darkensPicture: "调暗画面，显示器自身的亮度不变。",
            movesLightThenDarkens: "先调节显示器自身的亮度，再调暗画面。")
        case .zhTW: return .init(
            toggle: "調整顯示器本身",
            caption: "透過 DDC/CI 更改顯示器本身的亮度和對比，而不是調暗畫面。可能需要在顯示器選單中開啟 DDC/CI。沒有回應的顯示器仍會調暗畫面。",
            contrast: "對比",
            movesLight: "調整顯示器本身的亮度。",
            darkensPicture: "調暗畫面，顯示器本身的亮度不變。",
            movesLightThenDarkens: "先調整顯示器本身的亮度，再調暗畫面。")
        case .zhHK: return .init(
            toggle: "調校顯示器本身",
            caption: "透過 DDC/CI 更改顯示器本身的亮度和對比度，而不是調暗畫面。可能需要在顯示器選單中開啟 DDC/CI。沒有回應的顯示器仍會調暗畫面。",
            contrast: "對比度",
            movesLight: "調校顯示器本身的亮度。",
            darkensPicture: "調暗畫面，顯示器本身的亮度不變。",
            movesLightThenDarkens: "先調校顯示器本身的亮度，再調暗畫面。")
        case .sk: return .init(
            toggle: "Nastavovať samotný monitor",
            caption: "Mení jas a kontrast samotného monitora cez DDC/CI namiesto stmavenia obrazu. Možno bude treba zapnúť DDC/CI v ponuke monitora. Ak monitor neodpovie, obraz sa naďalej stmavuje.",
            contrast: "Kontrast",
            movesLight: "Mení svetlo samotnej obrazovky.",
            darkensPicture: "Stmavuje obraz, svetlo obrazovky sa nemení.",
            movesLightThenDarkens: "Mení svetlo samotnej obrazovky a potom stmavuje obraz.")
        case .uk: return .init(
            toggle: "Налаштовувати сам монітор",
            caption: "Змінює яскравість і контрастність самого монітора через DDC/CI, а не затемнює зображення. Можливо, DDC/CI потрібно ввімкнути в меню монітора. Якщо монітор не відповідає, зображення й далі затемнюється.",
            contrast: "Контрастність",
            movesLight: "Змінює підсвітку самого екрана.",
            darkensPicture: "Затемнює зображення, підсвітка екрана не змінюється.",
            movesLightThenDarkens: "Змінює підсвітку самого екрана, потім затемнює зображення.")
        }
    }
}
