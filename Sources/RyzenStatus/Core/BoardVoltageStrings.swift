// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The "Voltages" group in Settings > Sensors: the motherboard's voltages
/// read from its Super I/O chip.
struct BoardVoltageStrings {
    let title: String
    /// The board picker's label.
    let motherboard: String
    let automatic: String
    /// %@ = the board found, "ASUS PRIME X370-PRO".
    let automaticFormat: String
    /// The choice that shows the chip's inputs, without a board.
    let chipInputs: String
    /// %@ = the chip, "Nuvoton NCT6799D".
    let chipFormat: String
    let rawFooter: String
    /// %@ = where the board's rails come from (LibreHardwareMonitor, lm-sensors).
    let boardFooterFormat: String
}

extension FeatureStrings {
    static func boardVoltages(_ language: AppLanguage) -> BoardVoltageStrings {
        switch language {
        case .enUS: return .enUS
        case .ptBR: return .ptBR
        case .tr: return .tr
        case .ru: return .ru
        case .es: return .es
        case .sk: return .sk
        case .de: return .de
        case .fr: return .fr
        case .it: return .it
        case .ja: return .ja
        case .ko: return .ko
        case .zhHans: return .zhHans
        case .zhTW, .zhHK: return .zhTW
        case .uk: return .uk
        }
    }
}

extension BoardVoltageStrings {
    static let enUS = BoardVoltageStrings(
        title: "Voltages",
        motherboard: "Motherboard",
        automatic: "Automatic",
        automaticFormat: "Automatic (%@)",
        chipInputs: "None: chip inputs",
        chipFormat: "Read from the %@ chip.",
        rawFooter: "These are readings at the chip’s inputs, before your board’s dividers, so +12 V, +5 V and +3.3 V read low here. Choose your motherboard to name each rail and scale it.",
        boardFooterFormat: "Rail names and dividers for this board come from %@. Compare them with the hardware monitor in your BIOS.")

    static let ptBR = BoardVoltageStrings(
        title: "Tensões",
        motherboard: "Placa-mãe",
        automatic: "Automático",
        automaticFormat: "Automático (%@)",
        chipInputs: "Nenhuma: entradas do chip",
        chipFormat: "Lidas do chip %@.",
        rawFooter: "São leituras nas entradas do chip, antes dos divisores da sua placa, por isso +12 V, +5 V e +3,3 V aparecem baixos aqui. Escolha sua placa-mãe para dar nome a cada linha e ajustar a escala.",
        boardFooterFormat: "Os nomes e divisores desta placa vêm do %@. Compare-os com o monitor de hardware da BIOS.")

    static let tr = BoardVoltageStrings(
        title: "Gerilimler",
        motherboard: "Anakart",
        automatic: "Otomatik",
        automaticFormat: "Otomatik (%@)",
        chipInputs: "Yok: yonga girişleri",
        chipFormat: "%@ yongasından okunur.",
        rawFooter: "Bunlar yonganın girişlerindeki, kartınızın bölücülerinden önceki değerlerdir; bu yüzden +12 V, +5 V ve +3,3 V burada düşük görünür. Her hattı adlandırıp ölçeklemek için anakartınızı seçin.",
        boardFooterFormat: "Bu kartın hat adları ve bölücüleri %@ kaynağından gelir. BIOS’taki donanım izleyicisiyle karşılaştırın.")

    static let ru = BoardVoltageStrings(
        title: "Напряжения",
        motherboard: "Материнская плата",
        automatic: "Автоматически",
        automaticFormat: "Автоматически (%@)",
        chipInputs: "Нет: входы микросхемы",
        chipFormat: "Считываются с микросхемы %@.",
        rawFooter: "Это значения на входах микросхемы, до делителей вашей платы, поэтому +12 В, +5 В и +3,3 В здесь занижены. Выберите материнскую плату, чтобы назвать каждую линию и пересчитать её.",
        boardFooterFormat: "Названия линий и делители для этой платы взяты из %@. Сверьте их с монитором оборудования в BIOS.")

    static let es = BoardVoltageStrings(
        title: "Voltajes",
        motherboard: "Placa base",
        automatic: "Automático",
        automaticFormat: "Automático (%@)",
        chipInputs: "Ninguna: entradas del chip",
        chipFormat: "Leídos del chip %@.",
        rawFooter: "Son lecturas en las entradas del chip, antes de los divisores de tu placa, así que +12 V, +5 V y +3,3 V se ven bajos aquí. Elige tu placa base para nombrar cada línea y escalarla.",
        boardFooterFormat: "Los nombres y divisores de esta placa vienen de %@. Compáralos con el monitor de hardware de tu BIOS.")

    static let sk = BoardVoltageStrings(
        title: "Napätia",
        motherboard: "Základná doska",
        automatic: "Automaticky",
        automaticFormat: "Automaticky (%@)",
        chipInputs: "Žiadna: vstupy čipu",
        chipFormat: "Čítané z čipu %@.",
        rawFooter: "Sú to hodnoty na vstupoch čipu, pred deličmi vašej dosky, preto sú tu +12 V, +5 V a +3,3 V nízke. Vyberte základnú dosku, aby sa každá vetva pomenovala a prepočítala.",
        boardFooterFormat: "Názvy vetiev a deliče pre túto dosku pochádzajú z %@. Porovnajte ich s monitorom hardvéru v systéme BIOS.")

    static let de = BoardVoltageStrings(
        title: "Spannungen",
        motherboard: "Mainboard",
        automatic: "Automatisch",
        automaticFormat: "Automatisch (%@)",
        chipInputs: "Keines: Chip-Eingänge",
        chipFormat: "Gelesen vom Chip %@.",
        rawFooter: "Das sind Werte an den Eingängen des Chips, vor den Spannungsteilern deines Boards, daher zeigen +12 V, +5 V und +3,3 V hier zu wenig. Wähle dein Mainboard, um jede Schiene zu benennen und richtig zu skalieren.",
        boardFooterFormat: "Schienennamen und Teiler für dieses Board stammen aus %@. Vergleiche sie mit der Hardwareüberwachung im BIOS.")

    static let fr = BoardVoltageStrings(
        title: "Tensions",
        motherboard: "Carte mère",
        automatic: "Automatique",
        automaticFormat: "Automatique (%@)",
        chipInputs: "Aucune : entrées de la puce",
        chipFormat: "Lues sur la puce %@.",
        rawFooter: "Ce sont les valeurs aux entrées de la puce, avant les diviseurs de votre carte : +12 V, +5 V et +3,3 V paraissent donc bas ici. Choisissez votre carte mère pour nommer chaque ligne et la mettre à l’échelle.",
        boardFooterFormat: "Les noms et diviseurs de cette carte viennent de %@. Comparez-les avec le moniteur matériel du BIOS.")

    static let it = BoardVoltageStrings(
        title: "Tensioni",
        motherboard: "Scheda madre",
        automatic: "Automatica",
        automaticFormat: "Automatica (%@)",
        chipInputs: "Nessuna: ingressi del chip",
        chipFormat: "Lette dal chip %@.",
        rawFooter: "Sono letture agli ingressi del chip, prima dei partitori della scheda, quindi +12 V, +5 V e +3,3 V qui risultano bassi. Scegli la tua scheda madre per dare un nome a ogni linea e scalarla.",
        boardFooterFormat: "I nomi e i partitori di questa scheda vengono da %@. Confrontali con il monitor hardware del BIOS.")

    static let ja = BoardVoltageStrings(
        title: "電圧",
        motherboard: "マザーボード",
        automatic: "自動",
        automaticFormat: "自動（%@）",
        chipInputs: "なし：チップの入力",
        chipFormat: "%@ チップから読み取り。",
        rawFooter: "これはボードの分圧回路を通る前の、チップ入力での値です。そのため +12 V、+5 V、+3.3 V は低く表示されます。マザーボードを選ぶと、各電源ラインの名前と換算が適用されます。",
        boardFooterFormat: "このボードのライン名と分圧値は %@ によるものです。BIOS のハードウェアモニタと比べてください。")

    static let ko = BoardVoltageStrings(
        title: "전압",
        motherboard: "메인보드",
        automatic: "자동",
        automaticFormat: "자동(%@)",
        chipInputs: "없음: 칩 입력",
        chipFormat: "%@ 칩에서 읽음.",
        rawFooter: "보드의 분압 회로를 거치기 전, 칩 입력에서 읽은 값입니다. 그래서 +12 V, +5 V, +3.3 V가 낮게 표시됩니다. 메인보드를 선택하면 각 전원 라인의 이름과 환산이 적용됩니다.",
        boardFooterFormat: "이 보드의 라인 이름과 분압 값은 %@에서 가져왔습니다. BIOS의 하드웨어 모니터와 비교해 보세요.")

    static let zhHans = BoardVoltageStrings(
        title: "电压",
        motherboard: "主板",
        automatic: "自动",
        automaticFormat: "自动（%@）",
        chipInputs: "无：芯片输入",
        chipFormat: "读取自 %@ 芯片。",
        rawFooter: "这些是芯片输入端的读数，未经主板分压电阻换算，因此 +12 V、+5 V 和 +3.3 V 在这里偏低。选择你的主板即可为每路电压命名并换算。",
        boardFooterFormat: "此主板的电压名称和分压值来自 %@。请与 BIOS 中的硬件监控对照。")

    static let zhTW = BoardVoltageStrings(
        title: "電壓",
        motherboard: "主機板",
        automatic: "自動",
        automaticFormat: "自動（%@）",
        chipInputs: "無：晶片輸入",
        chipFormat: "讀取自 %@ 晶片。",
        rawFooter: "這些是晶片輸入端的讀數，未經主機板分壓電阻換算，因此 +12 V、+5 V 和 +3.3 V 在這裡偏低。選擇你的主機板即可為每路電壓命名並換算。",
        boardFooterFormat: "此主機板的電壓名稱和分壓值來自 %@。請與 BIOS 中的硬體監控對照。")

    static let uk = BoardVoltageStrings(
        title: "Напруги",
        motherboard: "Материнська плата",
        automatic: "Автоматично",
        automaticFormat: "Автоматично (%@)",
        chipInputs: "Немає: входи мікросхеми",
        chipFormat: "Зчитуються з мікросхеми %@.",
        rawFooter: "Це значення на входах мікросхеми, до дільників вашої плати, тому +12 В, +5 В і +3,3 В тут занижені. Виберіть материнську плату, щоб назвати кожну лінію й перерахувати її.",
        boardFooterFormat: "Назви ліній і дільники для цієї плати взято з %@. Звірте їх із монітором обладнання в BIOS.")
}
