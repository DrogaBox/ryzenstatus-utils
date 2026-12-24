// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The motherboard's embedded controller: the group in Settings > Sensors,
/// the pump in Settings > Fans, and the readings for the menu bar.
struct BoardControllerStrings {
    let title: String
    let pump: String
    let cpuCurrent: String
    /// As printed on the board, in every language.
    let vrm: String
    let chipset: String
    let waterIn: String
    let waterOut: String
    let waterFlow: String
    /// In the menu bar's list, next to the CPU and GPU temperatures.
    let vrmTemperature: String
    let chipsetTemperature: String
    let noReading: String
    /// Has not turned since the Mac started: not a speed of 0.
    let zeroSinceStart: String
    let silent: String
    let switchedOff: String
    let notFound: String
    let footer: String
    let flowUnit: String
    let pumpCaption: String

    func name(of sensor: BoardControllerSensor) -> String {
        switch sensor.kind {
        case .pump: return pump
        case .cpuCurrent: return cpuCurrent
        case .vrm: return vrm
        case .chipset: return chipset
        case .waterIn: return waterIn
        case .waterOut: return waterOut
        case .waterFlow: return waterFlow
        case .tSensor, nil: return sensor.name
        }
    }

    /// Why there are no numbers; nil while the controller answers.
    func explanation(of state: BoardControllerReading.State) -> String? {
        switch state {
        case .answering: return nil
        case .switchedOff: return switchedOff
        case .notFound: return notFound
        case .silent: return silent
        }
    }
}

extension FeatureStrings {
    static func boardController(_ language: AppLanguage) -> BoardControllerStrings {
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

extension BoardControllerStrings {
    static let enUS = BoardControllerStrings(
        title: "Motherboard Sensors",
        pump: "AIO pump",
        cpuCurrent: "CPU current",
        vrm: "VRM",
        chipset: "Chipset",
        waterIn: "Water in",
        waterOut: "Water out",
        waterFlow: "Water flow",
        vrmTemperature: "VRM temperature",
        chipsetTemperature: "Chipset temperature",
        noReading: "No reading",
        zeroSinceStart: "Reads 0 since startup",
        silent: "The motherboard’s controller stopped answering. There are no readings until you restart your Mac.",
        switchedOff: "These readings are turned off by the boot argument -amdnoec.",
        notFound: "This BIOS version doesn’t have what the driver looks for, so it leaves the controller alone.",
        footer: "Read from the motherboard’s own controller. Take these values as a guide, and compare them with the hardware monitor in your BIOS.",
        flowUnit: "The motherboard doesn’t say in which unit it measures the water flow.",
        pumpCaption: "Read from the motherboard’s own controller. It can’t be changed here.")

    static let ptBR = BoardControllerStrings(
        title: "Sensores da placa-mãe",
        pump: "Bomba do AIO",
        cpuCurrent: "Corrente da CPU",
        vrm: "VRM",
        chipset: "Chipset",
        waterIn: "Entrada de água",
        waterOut: "Saída de água",
        waterFlow: "Fluxo de água",
        vrmTemperature: "Temperatura do VRM",
        chipsetTemperature: "Temperatura do chipset",
        noReading: "Sem leitura",
        zeroSinceStart: "Marca 0 desde a inicialização",
        silent: "O controlador da placa-mãe parou de responder. Não haverá leituras até você reiniciar o Mac.",
        switchedOff: "Estas leituras estão desativadas pelo argumento de inicialização -amdnoec.",
        notFound: "Esta versão da BIOS não tem o que o driver procura, então ele não mexe no controlador.",
        footer: "Lidos do controlador da própria placa-mãe. Use estes valores como referência e compare-os com o monitor de hardware da BIOS.",
        flowUnit: "A placa-mãe não informa em que unidade mede o fluxo de água.",
        pumpCaption: "Lida do controlador da própria placa-mãe. Não pode ser alterada aqui.")

    static let tr = BoardControllerStrings(
        title: "Anakart Sensörleri",
        pump: "AIO pompası",
        cpuCurrent: "CPU akımı",
        vrm: "VRM",
        chipset: "Yonga seti",
        waterIn: "Su girişi",
        waterOut: "Su çıkışı",
        waterFlow: "Su akışı",
        vrmTemperature: "VRM sıcaklığı",
        chipsetTemperature: "Yonga seti sıcaklığı",
        noReading: "Okuma yok",
        zeroSinceStart: "Açılıştan beri 0 gösteriyor",
        silent: "Anakartın denetleyicisi yanıt vermeyi bıraktı. Mac’inizi yeniden başlatana kadar okuma yok.",
        switchedOff: "Bu okumalar -amdnoec önyükleme argümanıyla kapatılmış.",
        notFound: "Bu BIOS sürümünde sürücünün aradığı şey yok, bu yüzden denetleyiciye dokunmuyor.",
        footer: "Anakartın kendi denetleyicisinden okunur. Bu değerleri yol gösterici olarak alın ve BIOS’taki donanım izleyicisiyle karşılaştırın.",
        flowUnit: "Anakart su akışını hangi birimle ölçtüğünü belirtmiyor.",
        pumpCaption: "Anakartın kendi denetleyicisinden okunur. Buradan değiştirilemez.")

    static let ru = BoardControllerStrings(
        title: "Датчики материнской платы",
        pump: "Помпа СЖО",
        cpuCurrent: "Ток процессора",
        vrm: "VRM",
        chipset: "Чипсет",
        waterIn: "Вода на входе",
        waterOut: "Вода на выходе",
        waterFlow: "Поток воды",
        vrmTemperature: "Температура VRM",
        chipsetTemperature: "Температура чипсета",
        noReading: "Нет показаний",
        zeroSinceStart: "0 с момента запуска",
        silent: "Контроллер материнской платы перестал отвечать. Показаний не будет до перезагрузки Mac.",
        switchedOff: "Эти показания отключены аргументом загрузки -amdnoec.",
        notFound: "В этой версии BIOS нет того, что ищет драйвер, поэтому он не трогает контроллер.",
        footer: "Считываются с собственного контроллера материнской платы. Считайте эти значения ориентировочными и сверьте их с монитором оборудования в BIOS.",
        flowUnit: "Материнская плата не сообщает, в каких единицах измеряет поток воды.",
        pumpCaption: "Считывается с собственного контроллера материнской платы. Здесь изменить нельзя.")

    static let es = BoardControllerStrings(
        title: "Sensores de la placa base",
        pump: "Bomba del AIO",
        cpuCurrent: "Corriente de la CPU",
        vrm: "VRM",
        chipset: "Chipset",
        waterIn: "Entrada de agua",
        waterOut: "Salida de agua",
        waterFlow: "Caudal de agua",
        vrmTemperature: "Temperatura del VRM",
        chipsetTemperature: "Temperatura del chipset",
        noReading: "Sin lectura",
        zeroSinceStart: "Marca 0 desde el arranque",
        silent: "El controlador de la placa base dejó de responder. No habrá lecturas hasta que reinicies el Mac.",
        switchedOff: "Estas lecturas están desactivadas por el argumento de arranque -amdnoec.",
        notFound: "Esta versión del BIOS no tiene lo que busca el driver, así que no lee ese controlador.",
        footer: "Se leen del controlador de la propia placa base. Toma estos valores como orientación y compáralos con el monitor de hardware de tu BIOS.",
        flowUnit: "La placa base no dice en qué unidad mide el caudal de agua.",
        pumpCaption: "Se lee del controlador de la propia placa base. No se puede cambiar desde aquí.")

    static let sk = BoardControllerStrings(
        title: "Senzory základnej dosky",
        pump: "Čerpadlo AIO",
        cpuCurrent: "Prúd CPU",
        vrm: "VRM",
        chipset: "Čipset",
        waterIn: "Voda na vstupe",
        waterOut: "Voda na výstupe",
        waterFlow: "Prietok vody",
        vrmTemperature: "Teplota VRM",
        chipsetTemperature: "Teplota čipsetu",
        noReading: "Bez údaja",
        zeroSinceStart: "Od spustenia ukazuje 0",
        silent: "Radič základnej dosky prestal odpovedať. Údaje nebudú, kým Mac nereštartujete.",
        switchedOff: "Tieto údaje sú vypnuté zavádzacím argumentom -amdnoec.",
        notFound: "Táto verzia systému BIOS nemá to, čo ovládač hľadá, preto necháva radič na pokoji.",
        footer: "Čítajú sa z vlastného radiča základnej dosky. Berte ich ako orientačné a porovnajte ich s monitorom hardvéru v systéme BIOS.",
        flowUnit: "Základná doska neuvádza, v akej jednotke meria prietok vody.",
        pumpCaption: "Číta sa z vlastného radiča základnej dosky. Tu sa nedá zmeniť.")

    static let de = BoardControllerStrings(
        title: "Mainboard-Sensoren",
        pump: "AIO-Pumpe",
        cpuCurrent: "CPU-Strom",
        vrm: "VRM",
        chipset: "Chipsatz",
        waterIn: "Wasser Eingang",
        waterOut: "Wasser Ausgang",
        waterFlow: "Wasserdurchfluss",
        vrmTemperature: "VRM-Temperatur",
        chipsetTemperature: "Chipsatz-Temperatur",
        noReading: "Kein Messwert",
        zeroSinceStart: "Seit dem Start 0",
        silent: "Der Controller des Mainboards antwortet nicht mehr. Bis zum Neustart des Mac gibt es keine Messwerte.",
        switchedOff: "Diese Messwerte sind durch das Boot-Argument -amdnoec ausgeschaltet.",
        notFound: "Dieser BIOS-Version fehlt, wonach der Treiber sucht, deshalb lässt er den Controller in Ruhe.",
        footer: "Vom Controller des Mainboards gelesen. Betrachte diese Werte als Richtwerte und vergleiche sie mit der Hardwareüberwachung im BIOS.",
        flowUnit: "Das Mainboard gibt nicht an, in welcher Einheit es den Wasserdurchfluss misst.",
        pumpCaption: "Vom Controller des Mainboards gelesen. Hier nicht änderbar.")

    static let fr = BoardControllerStrings(
        title: "Capteurs de la carte mère",
        pump: "Pompe AIO",
        cpuCurrent: "Courant du processeur",
        vrm: "VRM",
        chipset: "Chipset",
        waterIn: "Entrée d’eau",
        waterOut: "Sortie d’eau",
        waterFlow: "Débit d’eau",
        vrmTemperature: "Température du VRM",
        chipsetTemperature: "Température du chipset",
        noReading: "Aucune mesure",
        zeroSinceStart: "Affiche 0 depuis le démarrage",
        silent: "Le contrôleur de la carte mère ne répond plus. Il n’y aura aucune mesure avant le redémarrage du Mac.",
        switchedOff: "Ces mesures sont désactivées par l’argument de démarrage -amdnoec.",
        notFound: "Cette version du BIOS n’a pas ce que cherche le pilote, qui ne touche donc pas au contrôleur.",
        footer: "Lues sur le contrôleur de la carte mère. Prenez ces valeurs à titre indicatif et comparez-les avec le moniteur matériel du BIOS.",
        flowUnit: "La carte mère n’indique pas dans quelle unité elle mesure le débit d’eau.",
        pumpCaption: "Lue sur le contrôleur de la carte mère. Elle ne peut pas être modifiée ici.")

    static let it = BoardControllerStrings(
        title: "Sensori della scheda madre",
        pump: "Pompa AIO",
        cpuCurrent: "Corrente della CPU",
        vrm: "VRM",
        chipset: "Chipset",
        waterIn: "Ingresso acqua",
        waterOut: "Uscita acqua",
        waterFlow: "Flusso d’acqua",
        vrmTemperature: "Temperatura del VRM",
        chipsetTemperature: "Temperatura del chipset",
        noReading: "Nessuna lettura",
        zeroSinceStart: "Segna 0 dall’avvio",
        silent: "Il controller della scheda madre ha smesso di rispondere. Non ci saranno letture finché non riavvii il Mac.",
        switchedOff: "Queste letture sono disattivate dall’argomento di avvio -amdnoec.",
        notFound: "Questa versione del BIOS non ha ciò che il driver cerca, quindi il controller non viene toccato.",
        footer: "Letti dal controller della scheda madre. Prendi questi valori come indicazione e confrontali con il monitor hardware del BIOS.",
        flowUnit: "La scheda madre non indica in quale unità misura il flusso d’acqua.",
        pumpCaption: "Letta dal controller della scheda madre. Non si può modificare da qui.")

    static let ja = BoardControllerStrings(
        title: "マザーボードのセンサー",
        pump: "AIO ポンプ",
        cpuCurrent: "CPU 電流",
        vrm: "VRM",
        chipset: "チップセット",
        waterIn: "水温（入口）",
        waterOut: "水温（出口）",
        waterFlow: "水流",
        vrmTemperature: "VRM の温度",
        chipsetTemperature: "チップセットの温度",
        noReading: "読み取りなし",
        zeroSinceStart: "起動時から 0 のまま",
        silent: "マザーボードのコントローラが応答しなくなりました。Mac を再起動するまで値は読み取れません。",
        switchedOff: "この読み取りは起動引数 -amdnoec でオフになっています。",
        notFound: "このバージョンの BIOS にはドライバが探すものがないため、コントローラには触れません。",
        footer: "マザーボード自身のコントローラから読み取った値です。目安として扱い、BIOS のハードウェアモニタと比べてください。",
        flowUnit: "マザーボードは水流の単位を示していません。",
        pumpCaption: "マザーボード自身のコントローラから読み取った値です。ここでは変更できません。")

    static let ko = BoardControllerStrings(
        title: "메인보드 센서",
        pump: "AIO 펌프",
        cpuCurrent: "CPU 전류",
        vrm: "VRM",
        chipset: "칩셋",
        waterIn: "수온(입구)",
        waterOut: "수온(출구)",
        waterFlow: "유량",
        vrmTemperature: "VRM 온도",
        chipsetTemperature: "칩셋 온도",
        noReading: "측정값 없음",
        zeroSinceStart: "시동 후 계속 0",
        silent: "메인보드 컨트롤러가 응답하지 않습니다. Mac을 재시동할 때까지 측정값이 없습니다.",
        switchedOff: "이 측정값은 부트 인자 -amdnoec로 꺼져 있습니다.",
        notFound: "이 BIOS 버전에는 드라이버가 찾는 항목이 없어 컨트롤러를 건드리지 않습니다.",
        footer: "메인보드의 자체 컨트롤러에서 읽은 값입니다. 참고용으로 보고 BIOS의 하드웨어 모니터와 비교해 보세요.",
        flowUnit: "메인보드는 유량을 어떤 단위로 측정하는지 알려 주지 않습니다.",
        pumpCaption: "메인보드의 자체 컨트롤러에서 읽은 값입니다. 여기에서 변경할 수 없습니다.")

    static let zhHans = BoardControllerStrings(
        title: "主板传感器",
        pump: "一体式水冷泵",
        cpuCurrent: "CPU 电流",
        vrm: "VRM",
        chipset: "芯片组",
        waterIn: "进水温度",
        waterOut: "出水温度",
        waterFlow: "水流量",
        vrmTemperature: "VRM 温度",
        chipsetTemperature: "芯片组温度",
        noReading: "无读数",
        zeroSinceStart: "启动后一直为 0",
        silent: "主板控制器已停止响应。重新启动 Mac 之前不会有读数。",
        switchedOff: "这些读数已被启动参数 -amdnoec 关闭。",
        notFound: "此 BIOS 版本没有驱动程序要找的内容，因此不会访问控制器。",
        footer: "读取自主板自身的控制器。这些数值仅供参考，请与 BIOS 中的硬件监控对照。",
        flowUnit: "主板没有说明水流量使用的单位。",
        pumpCaption: "读取自主板自身的控制器，无法在此更改。")

    static let zhTW = BoardControllerStrings(
        title: "主機板感測器",
        pump: "一體式水冷幫浦",
        cpuCurrent: "CPU 電流",
        vrm: "VRM",
        chipset: "晶片組",
        waterIn: "進水溫度",
        waterOut: "出水溫度",
        waterFlow: "水流量",
        vrmTemperature: "VRM 溫度",
        chipsetTemperature: "晶片組溫度",
        noReading: "無讀數",
        zeroSinceStart: "開機後一直為 0",
        silent: "主機板控制器已停止回應。重新啟動 Mac 之前不會有讀數。",
        switchedOff: "這些讀數已被開機參數 -amdnoec 關閉。",
        notFound: "此 BIOS 版本沒有驅動程式要找的內容，因此不會存取控制器。",
        footer: "讀取自主機板本身的控制器。這些數值僅供參考，請與 BIOS 中的硬體監控對照。",
        flowUnit: "主機板沒有說明水流量使用的單位。",
        pumpCaption: "讀取自主機板本身的控制器，無法在此更改。")

    static let uk = BoardControllerStrings(
        title: "Датчики материнської плати",
        pump: "Помпа СРО",
        cpuCurrent: "Струм процесора",
        vrm: "VRM",
        chipset: "Чипсет",
        waterIn: "Вода на вході",
        waterOut: "Вода на виході",
        waterFlow: "Потік води",
        vrmTemperature: "Температура VRM",
        chipsetTemperature: "Температура чипсета",
        noReading: "Немає показів",
        zeroSinceStart: "0 від моменту запуску",
        silent: "Контролер материнської плати перестав відповідати. Показів не буде до перезапуску Mac.",
        switchedOff: "Ці покази вимкнено аргументом завантаження -amdnoec.",
        notFound: "У цій версії BIOS немає того, що шукає драйвер, тому він не чіпає контролер.",
        footer: "Зчитуються з власного контролера материнської плати. Вважайте ці значення орієнтовними та звірте їх із монітором обладнання в BIOS.",
        flowUnit: "Материнська плата не повідомляє, у яких одиницях вимірює потік води.",
        pumpCaption: "Зчитується з власного контролера материнської плати. Тут змінити не можна.")
}
