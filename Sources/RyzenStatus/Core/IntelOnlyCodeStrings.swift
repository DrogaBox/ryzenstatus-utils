// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Strings for the "Apps with Intel-only code" section of the Hardware
/// Validation page. Same contract as the other FeatureStrings structs:
/// memberwise init with labeled arguments in declaration order, one static
/// per language, all in this file. Product names (Intel MKL, IntelMKLFixup,
/// FriendlyAMD, Lilu, Krisp, SIP) stay untranslated. The count is written as
/// "label: number", so no noun has to agree with it.
struct IntelOnlyCodeStrings {
    let title: String
    let explanation: String
    let scanButton: String
    let cancelButton: String
    /// One `%d`: the number of files checked so far.
    let checkedFormat: String
    let scanHint: String
    let emptyState: String
    let revealInFinder: String
    let kindMKL: String
    let kindFastMemory: String
    let fixHeader: String
    let fixupLoaded: String
    let fixupDescription: String
    let friendlyAMDDescription: String
    let fastMemoryNote: String
}

extension FeatureStrings {
    static func intelOnlyCode(_ language: AppLanguage) -> IntelOnlyCodeStrings {
        switch language {
        case .enUS: return .enUS
        case .ptBR: return .ptBR
        case .tr: return .tr
        case .ru: return .ru
        case .es: return .es
        case .de: return .de
        case .fr: return .fr
        case .it: return .it
        case .ja: return .ja
        case .ko: return .ko
        case .zhHans: return .zhHans
        case .zhTW: return .zhTW
        case .zhHK: return .zhHK
        case .sk: return .sk
        case .uk: return .uk
        }
    }
}

extension L10n {
    var intelOnlyCode: IntelOnlyCodeStrings {
        FeatureStrings.intelOnlyCode(language)
    }
}

extension IntelOnlyCodeStrings {
    static let enUS = IntelOnlyCodeStrings(
        title: "Apps with Intel-only code",
        explanation: "Some apps bundle Intel code that only works properly on Intel processors. Some features may not work, or the app may crash, on AMD processors. RyzenStatus only reads the apps; it never changes them.",
        scanButton: "Scan Apps",
        cancelButton: "Cancel",
        checkedFormat: "Files checked: %d",
        scanHint: "Looks in Applications, the modules Discord downloads and audio plug-ins. This can take a minute.",
        emptyState: "No apps with Intel-only code were found.",
        revealInFinder: "Reveal in Finder",
        kindMKL: "Intel MKL processor check",
        kindFastMemory: "Intel compiler memory routines",
        fixHeader: "How to fix it",
        fixupLoaded: "IntelMKLFixup is loaded, so the Intel MKL check is already taken care of.",
        fixupDescription: "A Lilu kext that answers the Intel MKL check in memory. Apps stay untouched and keep working after they update. It is still a prerelease.",
        friendlyAMDDescription: "Patches the app’s files on disk. It has to be run again after every app update, the app has to be re-signed, and Krisp needs SIP turned off.",
        fastMemoryNote: "IntelMKLFixup does not cover the Intel compiler memory routines. FriendlyAMD can patch them."
    )

    static let ptBR = IntelOnlyCodeStrings(
        title: "Apps com código só para Intel",
        explanation: "Alguns apps trazem código da Intel que só funciona direito em processadores Intel. Em processadores AMD, alguns recursos podem não funcionar ou o app pode fechar sozinho. O RyzenStatus apenas lê os apps; nunca os altera.",
        scanButton: "Verificar apps",
        cancelButton: "Cancelar",
        checkedFormat: "Arquivos verificados: %d",
        scanHint: "Procura em Aplicativos, nos módulos que o Discord baixa e nos plug-ins de áudio. Pode levar um minuto.",
        emptyState: "Nenhum app com código só para Intel foi encontrado.",
        revealInFinder: "Mostrar no Finder",
        kindMKL: "Verificação de processador do Intel MKL",
        kindFastMemory: "Rotinas de memória do compilador da Intel",
        fixHeader: "Como resolver",
        fixupLoaded: "O IntelMKLFixup está carregado, então a verificação do Intel MKL já está resolvida.",
        fixupDescription: "Um kext do Lilu que responde à verificação do Intel MKL na memória. Os apps ficam intactos e continuam funcionando depois de atualizar. Ainda é uma versão prévia.",
        friendlyAMDDescription: "Modifica os arquivos do app no disco. É preciso rodá-lo de novo a cada atualização do app, o app precisa ser assinado novamente e o Krisp exige o SIP desativado.",
        fastMemoryNote: "O IntelMKLFixup não cobre as rotinas de memória do compilador da Intel. O FriendlyAMD consegue corrigi-las."
    )

    static let tr = IntelOnlyCodeStrings(
        title: "Yalnızca Intel’e özel kod içeren uygulamalar",
        explanation: "Bazı uygulamalar yalnızca Intel işlemcilerde düzgün çalışan Intel kodu içerir. AMD işlemcilerde bazı özellikler çalışmayabilir veya uygulama çökebilir. RyzenStatus uygulamaları yalnızca okur, asla değiştirmez.",
        scanButton: "Uygulamaları Tara",
        cancelButton: "Vazgeç",
        checkedFormat: "Denetlenen dosya: %d",
        scanHint: "Uygulamalar klasörüne, Discord’un indirdiği modüllere ve ses eklentilerine bakar. Bir dakika kadar sürebilir.",
        emptyState: "Yalnızca Intel’e özel kod içeren uygulama bulunamadı.",
        revealInFinder: "Finder’da göster",
        kindMKL: "Intel MKL işlemci denetimi",
        kindFastMemory: "Intel derleyicisinin bellek rutinleri",
        fixHeader: "Nasıl düzeltilir",
        fixupLoaded: "IntelMKLFixup yüklü, yani Intel MKL denetimi zaten çözülmüş durumda.",
        fixupDescription: "Intel MKL denetimini bellekte yanıtlayan bir Lilu kext’i. Uygulamalara dokunulmaz ve güncellemelerden sonra da çalışmaya devam ederler. Henüz ön sürüm aşamasındadır.",
        friendlyAMDDescription: "Uygulamanın diskteki dosyalarını yamalar. Her uygulama güncellemesinden sonra yeniden çalıştırılması ve uygulamanın yeniden imzalanması gerekir; Krisp için SIP’in kapatılması gerekir.",
        fastMemoryNote: "IntelMKLFixup, Intel derleyicisinin bellek rutinlerini kapsamaz. FriendlyAMD bunları yamalayabilir."
    )

    static let ru = IntelOnlyCodeStrings(
        title: "Приложения с кодом только для Intel",
        explanation: "Некоторые приложения содержат код Intel, который правильно работает только на процессорах Intel. На процессорах AMD часть функций может не работать, а приложение может аварийно завершаться. RyzenStatus только читает приложения и никогда их не изменяет.",
        scanButton: "Проверить приложения",
        cancelButton: "Отменить",
        checkedFormat: "Проверено файлов: %d",
        scanHint: "Проверяются «Программы», модули, которые загружает Discord, и аудиоплагины. Это может занять около минуты.",
        emptyState: "Приложения с кодом только для Intel не найдены.",
        revealInFinder: "Показать в Finder",
        kindMKL: "Проверка процессора в Intel MKL",
        kindFastMemory: "Функции работы с памятью компилятора Intel",
        fixHeader: "Как исправить",
        fixupLoaded: "IntelMKLFixup загружен, так что проверка Intel MKL уже обходится.",
        fixupDescription: "Kext для Lilu, который отвечает на проверку Intel MKL прямо в памяти. Приложения остаются нетронутыми и продолжают работать после обновлений. Пока это предварительная версия.",
        friendlyAMDDescription: "Изменяет файлы приложения на диске. Его нужно запускать заново после каждого обновления приложения, приложение нужно переподписать, а для Krisp придётся отключить SIP.",
        fastMemoryNote: "IntelMKLFixup не затрагивает функции работы с памятью компилятора Intel. FriendlyAMD может их исправить."
    )

    static let es = IntelOnlyCodeStrings(
        title: "Apps con código solo para Intel",
        explanation: "Algunas apps traen código de Intel que solo funciona bien en procesadores Intel. En procesadores AMD, algunas funciones pueden no andar o la app puede cerrarse de golpe. RyzenStatus solo lee las apps; nunca las modifica.",
        scanButton: "Revisar apps",
        cancelButton: "Cancelar",
        checkedFormat: "Archivos revisados: %d",
        scanHint: "Busca en Aplicaciones, en los módulos que descarga Discord y en los plug-ins de audio. Puede tardar un minuto.",
        emptyState: "No se encontraron apps con código solo para Intel.",
        revealInFinder: "Mostrar en Finder",
        kindMKL: "Verificación del procesador de Intel MKL",
        kindFastMemory: "Rutinas de memoria del compilador de Intel",
        fixHeader: "Cómo solucionarlo",
        fixupLoaded: "IntelMKLFixup está cargado, así que la verificación de Intel MKL ya está resuelta.",
        fixupDescription: "Un kext de Lilu que responde la verificación de Intel MKL en memoria. Las apps quedan intactas y siguen andando después de actualizarse. Todavía es una versión preliminar.",
        friendlyAMDDescription: "Parchea los archivos de la app en el disco. Hay que volver a usarlo después de cada actualización de la app, la app tiene que firmarse de nuevo y Krisp necesita el SIP desactivado.",
        fastMemoryNote: "IntelMKLFixup no cubre las rutinas de memoria del compilador de Intel. FriendlyAMD puede parchearlas."
    )

    static let de = IntelOnlyCodeStrings(
        title: "Apps mit Code nur für Intel",
        explanation: "Manche Apps enthalten Intel-Code, der nur auf Intel-Prozessoren richtig funktioniert. Auf AMD-Prozessoren funktionieren dann manche Funktionen nicht, oder die App stürzt ab. RyzenStatus liest die Apps nur und verändert sie nie.",
        scanButton: "Apps prüfen",
        cancelButton: "Abbrechen",
        checkedFormat: "Geprüfte Dateien: %d",
        scanHint: "Durchsucht „Programme“, die von Discord geladenen Module und Audio-Plug-ins. Das kann etwa eine Minute dauern.",
        emptyState: "Keine Apps mit Code nur für Intel gefunden.",
        revealInFinder: "Im Finder zeigen",
        kindMKL: "Prozessorprüfung von Intel MKL",
        kindFastMemory: "Speicherroutinen des Intel-Compilers",
        fixHeader: "So lässt es sich beheben",
        fixupLoaded: "IntelMKLFixup ist geladen, die Prüfung von Intel MKL ist also bereits erledigt.",
        fixupDescription: "Ein Lilu-Kext, der die Prüfung von Intel MKL im Arbeitsspeicher beantwortet. Die Apps bleiben unverändert und funktionieren auch nach Updates weiter. Noch eine Vorabversion.",
        friendlyAMDDescription: "Verändert die Dateien der App auf dem Datenträger. Es muss nach jedem Update der App erneut laufen, die App muss neu signiert werden, und Krisp braucht deaktiviertes SIP.",
        fastMemoryNote: "IntelMKLFixup deckt die Speicherroutinen des Intel-Compilers nicht ab. FriendlyAMD kann sie patchen."
    )

    static let fr = IntelOnlyCodeStrings(
        title: "Apps avec du code réservé à Intel",
        explanation: "Certaines apps embarquent du code Intel qui ne fonctionne correctement que sur les processeurs Intel. Sur un processeur AMD, certaines fonctions peuvent ne pas marcher, ou l’app peut planter. RyzenStatus se contente de lire les apps ; il ne les modifie jamais.",
        scanButton: "Analyser les apps",
        cancelButton: "Annuler",
        checkedFormat: "Fichiers vérifiés : %d",
        scanHint: "Parcourt Applications, les modules que Discord télécharge et les plug-ins audio. Cela peut prendre une minute.",
        emptyState: "Aucune app avec du code réservé à Intel n’a été trouvée.",
        revealInFinder: "Afficher dans le Finder",
        kindMKL: "Vérification du processeur par Intel MKL",
        kindFastMemory: "Routines mémoire du compilateur Intel",
        fixHeader: "Comment corriger",
        fixupLoaded: "IntelMKLFixup est chargé : la vérification d’Intel MKL est donc déjà réglée.",
        fixupDescription: "Un kext Lilu qui répond à la vérification d’Intel MKL en mémoire. Les apps restent intactes et continuent de fonctionner après leurs mises à jour. Encore en préversion.",
        friendlyAMDDescription: "Modifie les fichiers de l’app sur le disque. Il faut le relancer après chaque mise à jour de l’app, l’app doit être signée à nouveau, et Krisp exige que SIP soit désactivé.",
        fastMemoryNote: "IntelMKLFixup ne couvre pas les routines mémoire du compilateur Intel. FriendlyAMD peut les corriger."
    )

    static let it = IntelOnlyCodeStrings(
        title: "App con codice solo per Intel",
        explanation: "Alcune app includono codice Intel che funziona bene solo sui processori Intel. Sui processori AMD alcune funzioni potrebbero non andare, oppure l’app potrebbe chiudersi in modo anomalo. RyzenStatus si limita a leggere le app e non le modifica mai.",
        scanButton: "Analizza app",
        cancelButton: "Annulla",
        checkedFormat: "File controllati: %d",
        scanHint: "Cerca in Applicazioni, nei moduli che Discord scarica e nei plug-in audio. Può richiedere un minuto.",
        emptyState: "Nessuna app con codice solo per Intel trovata.",
        revealInFinder: "Mostra nel Finder",
        kindMKL: "Controllo del processore di Intel MKL",
        kindFastMemory: "Routine di memoria del compilatore Intel",
        fixHeader: "Come risolvere",
        fixupLoaded: "IntelMKLFixup è caricato, quindi il controllo di Intel MKL è già sistemato.",
        fixupDescription: "Un kext per Lilu che risponde al controllo di Intel MKL in memoria. Le app restano intatte e continuano a funzionare dopo gli aggiornamenti. È ancora una versione preliminare.",
        friendlyAMDDescription: "Modifica i file dell’app sul disco. Va rieseguito dopo ogni aggiornamento dell’app, l’app va firmata di nuovo e Krisp richiede SIP disattivato.",
        fastMemoryNote: "IntelMKLFixup non copre le routine di memoria del compilatore Intel. FriendlyAMD può correggerle."
    )

    static let ja = IntelOnlyCodeStrings(
        title: "Intel専用のコードを含むアプリ",
        explanation: "一部のアプリには、Intelプロセッサでしか正しく動かないIntelのコードが含まれています。AMDプロセッサでは一部の機能が動かなかったり、アプリが強制終了したりすることがあります。RyzenStatusはアプリを読み取るだけで、変更することはありません。",
        scanButton: "アプリをスキャン",
        cancelButton: "キャンセル",
        checkedFormat: "確認したファイル：%d",
        scanHint: "アプリケーション、Discordがダウンロードするモジュール、オーディオプラグインを調べます。1分ほどかかることがあります。",
        emptyState: "Intel専用のコードを含むアプリは見つかりませんでした。",
        revealInFinder: "Finderに表示",
        kindMKL: "Intel MKLのプロセッサチェック",
        kindFastMemory: "Intelコンパイラのメモリルーチン",
        fixHeader: "解決方法",
        fixupLoaded: "IntelMKLFixupが読み込まれているため、Intel MKLのチェックはすでに対処されています。",
        fixupDescription: "Intel MKLのチェックにメモリ上で応答するLiluのkextです。アプリには手を加えず、アップデート後もそのまま使えます。現在はプレリリース版です。",
        friendlyAMDDescription: "ディスク上のアプリのファイルを書き換えます。アプリをアップデートするたびに実行し直す必要があり、アプリの再署名も必要です。KrispではSIPを無効にする必要があります。",
        fastMemoryNote: "IntelMKLFixupはIntelコンパイラのメモリルーチンには対応していません。FriendlyAMDで修正できます。"
    )

    static let ko = IntelOnlyCodeStrings(
        title: "Intel 전용 코드가 있는 앱",
        explanation: "일부 앱에는 Intel 프로세서에서만 제대로 동작하는 Intel 코드가 들어 있습니다. AMD 프로세서에서는 일부 기능이 동작하지 않거나 앱이 강제 종료될 수 있습니다. RyzenStatus는 앱을 읽기만 하며 절대 변경하지 않습니다.",
        scanButton: "앱 검사",
        cancelButton: "취소",
        checkedFormat: "확인한 파일: %d",
        scanHint: "응용 프로그램, Discord가 내려받는 모듈, 오디오 플러그인을 살펴봅니다. 1분 정도 걸릴 수 있습니다.",
        emptyState: "Intel 전용 코드가 있는 앱을 찾지 못했습니다.",
        revealInFinder: "Finder에서 보기",
        kindMKL: "Intel MKL 프로세서 검사",
        kindFastMemory: "Intel 컴파일러 메모리 루틴",
        fixHeader: "해결 방법",
        fixupLoaded: "IntelMKLFixup이 로드되어 있으므로 Intel MKL 검사는 이미 해결되어 있습니다.",
        fixupDescription: "Intel MKL 검사에 메모리에서 응답하는 Lilu kext입니다. 앱은 그대로 두며 업데이트 후에도 계속 동작합니다. 아직 사전 출시 버전입니다.",
        friendlyAMDDescription: "디스크에 있는 앱 파일을 수정합니다. 앱을 업데이트할 때마다 다시 실행해야 하고, 앱을 다시 서명해야 하며, Krisp는 SIP를 꺼야 합니다.",
        fastMemoryNote: "IntelMKLFixup은 Intel 컴파일러 메모리 루틴을 다루지 않습니다. FriendlyAMD로 수정할 수 있습니다."
    )

    static let zhHans = IntelOnlyCodeStrings(
        title: "含有 Intel 专用代码的 App",
        explanation: "有些 App 附带的 Intel 代码只能在 Intel 处理器上正常运行。在 AMD 处理器上，部分功能可能无法使用，App 也可能崩溃。RyzenStatus 只读取这些 App，绝不会修改它们。",
        scanButton: "扫描 App",
        cancelButton: "取消",
        checkedFormat: "已检查文件：%d",
        scanHint: "检查“应用程序”、Discord 下载的模块和音频插件。可能需要一分钟左右。",
        emptyState: "未发现含有 Intel 专用代码的 App。",
        revealInFinder: "在访达中显示",
        kindMKL: "Intel MKL 处理器检查",
        kindFastMemory: "Intel 编译器内存例程",
        fixHeader: "解决方法",
        fixupLoaded: "IntelMKLFixup 已载入，因此 Intel MKL 检查已经得到处理。",
        fixupDescription: "一个 Lilu kext，在内存中应答 Intel MKL 检查。App 本身保持不变，更新后也能继续使用。目前仍是预发布版本。",
        friendlyAMDDescription: "直接修改磁盘上的 App 文件。每次 App 更新后都需要重新运行，App 需要重新签名，Krisp 还需要关闭 SIP。",
        fastMemoryNote: "IntelMKLFixup 不涵盖 Intel 编译器内存例程。FriendlyAMD 可以修补它们。"
    )

    static let zhTW = IntelOnlyCodeStrings(
        title: "含有 Intel 專用程式碼的 App",
        explanation: "有些 App 內含的 Intel 程式碼只能在 Intel 處理器上正常運作。在 AMD 處理器上，部分功能可能無法使用，App 也可能當掉。RyzenStatus 只會讀取這些 App，絕不會修改它們。",
        scanButton: "掃描 App",
        cancelButton: "取消",
        checkedFormat: "已檢查檔案：%d",
        scanHint: "會檢查「應用程式」、Discord 下載的模組和音訊外掛。可能需要一分鐘左右。",
        emptyState: "找不到含有 Intel 專用程式碼的 App。",
        revealInFinder: "在 Finder 中顯示",
        kindMKL: "Intel MKL 處理器檢查",
        kindFastMemory: "Intel 編譯器記憶體常式",
        fixHeader: "解決方式",
        fixupLoaded: "IntelMKLFixup 已載入，因此 Intel MKL 檢查已經處理好了。",
        fixupDescription: "一個 Lilu kext，會在記憶體中回應 Intel MKL 檢查。App 本身維持原狀，更新後也能繼續使用。目前仍是搶先版。",
        friendlyAMDDescription: "直接修改磁碟上的 App 檔案。每次 App 更新後都要重新執行，App 必須重新簽署，Krisp 還需要關閉 SIP。",
        fastMemoryNote: "IntelMKLFixup 不涵蓋 Intel 編譯器記憶體常式。FriendlyAMD 可以修補它們。"
    )

    static let zhHK = IntelOnlyCodeStrings(
        title: "含有 Intel 專用程式碼的 App",
        explanation: "有些 App 內附的 Intel 程式碼只能在 Intel 處理器上正常運作。在 AMD 處理器上，部分功能可能無法使用，App 亦可能當機。RyzenStatus 只會讀取這些 App，絕不會修改它們。",
        scanButton: "掃描 App",
        cancelButton: "取消",
        checkedFormat: "已檢查檔案：%d",
        scanHint: "會檢查「應用程式」、Discord 下載的模組和音訊插件。可能需要一分鐘左右。",
        emptyState: "找不到含有 Intel 專用程式碼的 App。",
        revealInFinder: "在 Finder 中顯示",
        kindMKL: "Intel MKL 處理器檢查",
        kindFastMemory: "Intel 編譯器記憶體例程",
        fixHeader: "解決方法",
        fixupLoaded: "IntelMKLFixup 已載入，所以 Intel MKL 檢查已經處理好。",
        fixupDescription: "一個 Lilu kext，會在記憶體中回應 Intel MKL 檢查。App 本身保持原狀，更新後亦可繼續使用。目前仍是預發佈版本。",
        friendlyAMDDescription: "直接修改磁碟上的 App 檔案。每次 App 更新後都要重新執行，App 需要重新簽署，Krisp 亦需要關閉 SIP。",
        fastMemoryNote: "IntelMKLFixup 並不涵蓋 Intel 編譯器記憶體例程。FriendlyAMD 可以修補它們。"
    )

    static let sk = IntelOnlyCodeStrings(
        title: "Aplikácie s kódom len pre Intel",
        explanation: "Niektoré aplikácie obsahujú kód od Intelu, ktorý správne funguje len na procesoroch Intel. Na procesoroch AMD nemusia niektoré funkcie fungovať alebo môže aplikácia spadnúť. RyzenStatus aplikácie len číta a nikdy ich nemení.",
        scanButton: "Prehľadať aplikácie",
        cancelButton: "Zrušiť",
        checkedFormat: "Skontrolované súbory: %d",
        scanHint: "Prehľadá Aplikácie, moduly, ktoré sťahuje Discord, a zvukové zásuvné moduly. Môže to trvať asi minútu.",
        emptyState: "Nenašli sa žiadne aplikácie s kódom len pre Intel.",
        revealInFinder: "Zobraziť vo Finderi",
        kindMKL: "Kontrola procesora v Intel MKL",
        kindFastMemory: "Pamäťové rutiny kompilátora Intel",
        fixHeader: "Ako to opraviť",
        fixupLoaded: "IntelMKLFixup je načítaný, takže kontrola Intel MKL je už vyriešená.",
        fixupDescription: "Kext pre Lilu, ktorý odpovedá na kontrolu Intel MKL priamo v pamäti. Aplikácie zostanú nedotknuté a fungujú aj po aktualizáciách. Zatiaľ ide o predbežnú verziu.",
        friendlyAMDDescription: "Upravuje súbory aplikácie na disku. Po každej aktualizácii aplikácie ho treba spustiť znova, aplikáciu treba znova podpísať a Krisp vyžaduje vypnutý SIP.",
        fastMemoryNote: "IntelMKLFixup nepokrýva pamäťové rutiny kompilátora Intel. FriendlyAMD ich dokáže opraviť."
    )

    static let uk = IntelOnlyCodeStrings(
        title: "Програми з кодом лише для Intel",
        explanation: "Деякі програми містять код Intel, який правильно працює лише на процесорах Intel. На процесорах AMD частина функцій може не працювати, а програма може аварійно завершуватися. RyzenStatus лише читає програми й ніколи їх не змінює.",
        scanButton: "Перевірити програми",
        cancelButton: "Скасувати",
        checkedFormat: "Перевірено файлів: %d",
        scanHint: "Перевіряються «Програми», модулі, які завантажує Discord, і аудіоплагіни. Це може тривати близько хвилини.",
        emptyState: "Програм із кодом лише для Intel не знайдено.",
        revealInFinder: "Показати у Finder",
        kindMKL: "Перевірка процесора в Intel MKL",
        kindFastMemory: "Функції роботи з пам’яттю компілятора Intel",
        fixHeader: "Як виправити",
        fixupLoaded: "IntelMKLFixup завантажено, тож перевірку Intel MKL уже обійдено.",
        fixupDescription: "Kext для Lilu, що відповідає на перевірку Intel MKL просто в пам’яті. Програми лишаються незмінними й працюють і після оновлень. Поки що це попередня версія.",
        friendlyAMDDescription: "Змінює файли програми на диску. Його треба запускати знову після кожного оновлення програми, програму потрібно підписати заново, а для Krisp доведеться вимкнути SIP.",
        fastMemoryNote: "IntelMKLFixup не охоплює функції роботи з пам’яттю компілятора Intel. FriendlyAMD може їх виправити."
    )
}
