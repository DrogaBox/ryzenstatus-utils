// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

/// The per-app Audio Unit effects' labels.
struct MixerEffectsStrings {
    /// The button that shows an app's effects, and its help tag.
    let effects: String
    let addEffect: String
    /// Shown in the Add menu while the installed effects are being listed.
    let findingEffects: String
    /// Shown in the Add menu when no Audio Unit effect is installed.
    let noEffectsInstalled: String
    /// The checkbox that turns one effect on or off.
    let effectOn: String
    /// After the name of a saved effect whose plugin cannot be loaded.
    let effectUnavailable: String
    let showInterface: String
    let removeEffect: String
    /// In the generic window of a plugin that has no parameters.
    let effectHasNoSettings: String

    static func localized(_ language: AppLanguage) -> MixerEffectsStrings {
        switch language {
        case .enUS: return .init(
            effects: "Effects", addEffect: "Add Effect", findingEffects: "Finding effects…",
            noEffectsInstalled: "No Audio Unit effects installed", effectOn: "On",
            effectUnavailable: "not available", showInterface: "Show Interface",
            removeEffect: "Remove Effect", effectHasNoSettings: "This effect has no settings.")
        case .ptBR: return .init(
            effects: "Efeitos", addEffect: "Adicionar efeito", findingEffects: "Procurando efeitos…",
            noEffectsInstalled: "Nenhum efeito Audio Unit instalado", effectOn: "Ativado",
            effectUnavailable: "indisponível", showInterface: "Mostrar interface",
            removeEffect: "Remover efeito", effectHasNoSettings: "Este efeito não tem ajustes.")
        case .tr: return .init(
            effects: "Efektler", addEffect: "Efekt ekle", findingEffects: "Efektler aranıyor…",
            noEffectsInstalled: "Yüklü Audio Unit efekti yok", effectOn: "Açık",
            effectUnavailable: "kullanılamıyor", showInterface: "Arayüzü göster",
            removeEffect: "Efekti kaldır", effectHasNoSettings: "Bu efektin ayarı yok.")
        case .ru: return .init(
            effects: "Эффекты", addEffect: "Добавить эффект", findingEffects: "Поиск эффектов…",
            noEffectsInstalled: "Эффекты Audio Unit не установлены", effectOn: "Вкл.",
            effectUnavailable: "недоступен", showInterface: "Показать интерфейс",
            removeEffect: "Удалить эффект", effectHasNoSettings: "У этого эффекта нет настроек.")
        case .es: return .init(
            effects: "Efectos", addEffect: "Añadir efecto", findingEffects: "Buscando efectos…",
            noEffectsInstalled: "No hay efectos Audio Unit instalados", effectOn: "Activado",
            effectUnavailable: "no disponible", showInterface: "Mostrar interfaz",
            removeEffect: "Quitar efecto", effectHasNoSettings: "Este efecto no tiene ajustes.")
        case .de: return .init(
            effects: "Effekte", addEffect: "Effekt hinzufügen", findingEffects: "Effekte werden gesucht …",
            noEffectsInstalled: "Keine Audio-Unit-Effekte installiert", effectOn: "Ein",
            effectUnavailable: "nicht verfügbar", showInterface: "Oberfläche anzeigen",
            removeEffect: "Effekt entfernen", effectHasNoSettings: "Dieser Effekt hat keine Einstellungen.")
        case .fr: return .init(
            effects: "Effets", addEffect: "Ajouter un effet", findingEffects: "Recherche des effets…",
            noEffectsInstalled: "Aucun effet Audio Unit installé", effectOn: "Activé",
            effectUnavailable: "indisponible", showInterface: "Afficher l’interface",
            removeEffect: "Supprimer l’effet", effectHasNoSettings: "Cet effet n’a pas de réglages.")
        case .it: return .init(
            effects: "Effetti", addEffect: "Aggiungi effetto", findingEffects: "Ricerca effetti…",
            noEffectsInstalled: "Nessun effetto Audio Unit installato", effectOn: "Attivo",
            effectUnavailable: "non disponibile", showInterface: "Mostra interfaccia",
            removeEffect: "Rimuovi effetto", effectHasNoSettings: "Questo effetto non ha impostazioni.")
        case .ja: return .init(
            effects: "エフェクト", addEffect: "エフェクトを追加", findingEffects: "エフェクトを検索中…",
            noEffectsInstalled: "Audio Unit エフェクトがインストールされていません", effectOn: "オン",
            effectUnavailable: "利用できません", showInterface: "インターフェイスを表示",
            removeEffect: "エフェクトを削除", effectHasNoSettings: "このエフェクトには設定がありません。")
        case .ko: return .init(
            effects: "효과", addEffect: "효과 추가", findingEffects: "효과 찾는 중…",
            noEffectsInstalled: "설치된 Audio Unit 효과 없음", effectOn: "켬",
            effectUnavailable: "사용할 수 없음", showInterface: "인터페이스 보기",
            removeEffect: "효과 제거", effectHasNoSettings: "이 효과에는 설정이 없습니다.")
        case .zhHans: return .init(
            effects: "效果", addEffect: "添加效果", findingEffects: "正在查找效果…",
            noEffectsInstalled: "未安装 Audio Unit 效果", effectOn: "开启",
            effectUnavailable: "不可用", showInterface: "显示界面",
            removeEffect: "移除效果", effectHasNoSettings: "此效果没有设置。")
        case .zhTW: return .init(
            effects: "效果", addEffect: "加入效果", findingEffects: "正在尋找效果…",
            noEffectsInstalled: "未安裝 Audio Unit 效果", effectOn: "開啟",
            effectUnavailable: "無法使用", showInterface: "顯示介面",
            removeEffect: "移除效果", effectHasNoSettings: "此效果沒有設定。")
        case .zhHK: return .init(
            effects: "效果", addEffect: "加入效果", findingEffects: "正在尋找效果…",
            noEffectsInstalled: "未安裝 Audio Unit 效果", effectOn: "開啟",
            effectUnavailable: "無法使用", showInterface: "顯示介面",
            removeEffect: "移除效果", effectHasNoSettings: "此效果沒有設定。")
        case .sk: return .init(
            effects: "Efekty", addEffect: "Pridať efekt", findingEffects: "Hľadajú sa efekty…",
            noEffectsInstalled: "Nie sú nainštalované žiadne efekty Audio Unit", effectOn: "Zapnuté",
            effectUnavailable: "nedostupný", showInterface: "Zobraziť rozhranie",
            removeEffect: "Odstrániť efekt", effectHasNoSettings: "Tento efekt nemá žiadne nastavenia.")
        case .uk: return .init(
            effects: "Ефекти", addEffect: "Додати ефект", findingEffects: "Пошук ефектів…",
            noEffectsInstalled: "Ефекти Audio Unit не встановлено", effectOn: "Увімк.",
            effectUnavailable: "недоступний", showInterface: "Показати інтерфейс",
            removeEffect: "Вилучити ефект", effectHasNoSettings: "Цей ефект не має налаштувань.")
        }
    }
}
