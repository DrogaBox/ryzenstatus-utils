// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

struct WhatsAppDownloadStrings {
    let title: String
    let hubDescription: String
    let intro: String
    let automatic: String
    let automaticCaption: String
    let folder: String
    let accessReady: String
    let accessDenied: String
    let fileTypes: String
    let image: String
    let video: String
    let audio: String
    let document: String
    let archive: String
    let other: String
    let retention: String
    let retentionCaption: String
    let daysFormat: String
    let noFiles: String
    let selectRules: String
    let cleanSelectedFormat: String
    let keep: String
    let activity: String
    let neverRun: String
    let lastRunFormat: String
    let nextRunFormat: String
    let firstTitle: String
    let firstMessageFormat: String
    let futureOnly: String
    let includeExisting: String
    let localNote: String
    let notificationTitle: String
    let notificationFormat: String
    let manageButton: String

    static func localized(_ language: AppLanguage) -> WhatsAppDownloadStrings {
        switch language {
        case .enUS: return .enUS
        case .ptBR: return .ptBR
        case .es: return .es
        case .tr: return .tr
        case .ru: return .ru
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

extension FeatureStrings {
    static func whatsAppDownloads(_ language: AppLanguage) -> WhatsAppDownloadStrings {
        WhatsAppDownloadStrings.localized(language)
    }
}

extension WhatsAppDownloadStrings {
    static let enUS = WhatsAppDownloadStrings(
        title: "WhatsApp downloads",
        hubDescription: "Keeps WhatsApp files in Downloads under control",
        intro: "Finds files that macOS confirms came from WhatsApp. File contents and chats are never read.",
        automatic: "Clean up automatically",
        automaticCaption: "Checks once a day and sends matching files older than your limit to the Trash.",
        folder: "Watched folder",
        accessReady: "Downloads is accessible",
        accessDenied: "RyzenStatus cannot access Downloads. Allow it in Files & Folders.",
        fileTypes: "File types",
        image: "Images",
        video: "Videos",
        audio: "Audio and voice notes",
        document: "Documents",
        archive: "Archives",
        other: "Other",
        retention: "Keep for",
        retentionCaption: "Recently edited files wait for the full period again.",
        daysFormat: "%d days",
        noFiles: "No confirmed WhatsApp files found in Downloads.",
        selectRules: "Select by my rules",
        cleanSelectedFormat: "Move %1$d to Trash · %2$@",
        keep: "Keep",
        activity: "Activity",
        neverRun: "No cleanup has run yet.",
        lastRunFormat: "Last cleanup %@: %d files · %@ · %d failed",
        nextRunFormat: "Next automatic check %@.",
        firstTitle: "What about existing files?",
        firstMessageFormat: "%d existing files already match your rules. Choose whether automation may manage them or only future downloads.",
        futureOnly: "Only future downloads",
        includeExisting: "Include existing files",
        localNote: "Only local file metadata is inspected. RyzenStatus never reads chats or file contents.",
        notificationTitle: "WhatsApp Cleanup",
        notificationFormat: "%1$d files (%2$@) moved to the Trash. %3$d failed.",
        manageButton: "Manage…"
    )

    static let es = WhatsAppDownloadStrings(
        title: "Descargas de WhatsApp",
        hubDescription: "Mantiene bajo control los archivos de WhatsApp en Descargas",
        intro: "Encuentra los archivos que macOS confirma que proceden de WhatsApp. Nunca lee su contenido ni tus chats.",
        automatic: "Limpiar automáticamente",
        automaticCaption: "Comprueba una vez al día y envía a la Papelera los archivos seleccionados que superen el plazo.",
        folder: "Carpeta vigilada",
        accessReady: "Descargas está accesible",
        accessDenied: "RyzenStatus no puede acceder a Descargas. Permite el acceso en Archivos y carpetas.",
        fileTypes: "Tipos de archivo",
        image: "Imágenes",
        video: "Vídeos",
        audio: "Audios y notas de voz",
        document: "Documentos",
        archive: "Comprimidos",
        other: "Otros",
        retention: "Conservar durante",
        retentionCaption: "Los archivos editados recientemente vuelven a esperar el plazo completo.",
        daysFormat: "%d días",
        noFiles: "No se encontraron archivos confirmados de WhatsApp en Descargas.",
        selectRules: "Seleccionar según mis reglas",
        cleanSelectedFormat: "Mover %1$d a la Papelera · %2$@",
        keep: "Conservar",
        activity: "Actividad",
        neverRun: "Todavía no se ha realizado ninguna limpieza.",
        lastRunFormat: "Última limpieza %@: %d archivos · %@ · %d fallidos",
        nextRunFormat: "Próxima comprobación automática %@.",
        firstTitle: "¿Qué hacemos con los archivos existentes?",
        firstMessageFormat: "%d archivos existentes ya cumplen tus reglas. Elige si la automatización puede gestionarlos o solo las futuras descargas.",
        futureOnly: "Solo futuras descargas",
        includeExisting: "Incluir los existentes",
        localNote: "Solo se consultan metadatos locales. RyzenStatus nunca lee los chats ni el contenido de los archivos.",
        notificationTitle: "Limpieza de WhatsApp",
        notificationFormat: "%1$d archivos (%2$@) movidos a la Papelera. %3$d fallidos.",
        manageButton: "Gestionar…"
    )

    static let ptBR = WhatsAppDownloadStrings(
        title: "Downloads do WhatsApp",
        hubDescription: "Mantém sob controle os arquivos do WhatsApp em Downloads",
        intro: "Encontra arquivos que o macOS confirma que vieram do WhatsApp. Nunca lê o conteúdo nem suas conversas.",
        automatic: "Limpar automaticamente",
        automaticCaption: "Verifica uma vez por dia e envia para a Lixeira os arquivos selecionados acima do prazo.",
        folder: "Pasta monitorada",
        accessReady: "Downloads está acessível",
        accessDenied: "O RyzenStatus não pode acessar Downloads. Permita em Arquivos e Pastas.",
        fileTypes: "Tipos de arquivo",
        image: "Imagens",
        video: "Vídeos",
        audio: "Áudios e mensagens de voz",
        document: "Documentos",
        archive: "Compactados",
        other: "Outros",
        retention: "Manter por",
        retentionCaption: "Arquivos editados recentemente aguardam o prazo completo novamente.",
        daysFormat: "%d dias",
        noFiles: "Nenhum arquivo confirmado do WhatsApp em Downloads.",
        selectRules: "Selecionar pelas minhas regras",
        cleanSelectedFormat: "Mover %1$d para a Lixeira · %2$@",
        keep: "Manter",
        activity: "Atividade",
        neverRun: "Nenhuma limpeza foi executada ainda.",
        lastRunFormat: "Última limpeza %@: %d arquivos · %@ · %d falharam",
        nextRunFormat: "Próxima verificação automática %@.",
        firstTitle: "E os arquivos existentes?",
        firstMessageFormat: "%d arquivos existentes já seguem suas regras. Escolha incluí-los ou gerenciar apenas downloads futuros.",
        futureOnly: "Só downloads futuros",
        includeExisting: "Incluir arquivos existentes",
        localNote: "Apenas metadados locais são consultados. O RyzenStatus nunca lê conversas nem o conteúdo dos arquivos.",
        notificationTitle: "Limpeza do WhatsApp",
        notificationFormat: "%1$d arquivos (%2$@) movidos para a Lixeira. %3$d falharam.",
        manageButton: "Gerenciar…"
    )

    static let de = WhatsAppDownloadStrings(
        title: "WhatsApp-Downloads",
        hubDescription: "Hält WhatsApp-Dateien in Downloads unter Kontrolle",
        intro: "Findet Dateien, deren Herkunft von macOS als WhatsApp bestätigt wird. Inhalte und Chats werden nie gelesen.",
        automatic: "Automatisch aufräumen",
        automaticCaption: "Prüft einmal täglich und verschiebt passende Dateien nach Ablauf der Frist in den Papierkorb.",
        folder: "Überwachter Ordner",
        accessReady: "Downloads ist zugänglich",
        accessDenied: "RyzenStatus kann nicht auf Downloads zugreifen. Erlaube den Zugriff unter Dateien & Ordner.",
        fileTypes: "Dateitypen",
        image: "Bilder",
        video: "Videos",
        audio: "Audio und Sprachnachrichten",
        document: "Dokumente",
        archive: "Archive",
        other: "Andere",
        retention: "Aufbewahren für",
        retentionCaption: "Kürzlich bearbeitete Dateien warten erneut die volle Frist.",
        daysFormat: "%d Tage",
        noFiles: "Keine bestätigten WhatsApp-Dateien in Downloads gefunden.",
        selectRules: "Nach meinen Regeln auswählen",
        cleanSelectedFormat: "%1$d in den Papierkorb · %2$@",
        keep: "Behalten",
        activity: "Aktivität",
        neverRun: "Noch keine Bereinigung ausgeführt.",
        lastRunFormat: "Letzte Bereinigung %@: %d Dateien · %@ · %d fehlgeschlagen",
        nextRunFormat: "Nächste automatische Prüfung %@.",
        firstTitle: "Was ist mit vorhandenen Dateien?",
        firstMessageFormat: "%d vorhandene Dateien erfüllen bereits deine Regeln. Wähle, ob sie oder nur künftige Downloads verwaltet werden.",
        futureOnly: "Nur zukünftige Downloads",
        includeExisting: "Vorhandene Dateien einbeziehen",
        localNote: "Nur lokale Metadaten werden geprüft. RyzenStatus liest weder Chats noch Dateiinhalte.",
        notificationTitle: "WhatsApp-Bereinigung",
        notificationFormat: "%1$d Dateien (%2$@) in den Papierkorb verschoben. %3$d fehlgeschlagen.",
        manageButton: "Verwalten…"
    )

    static let fr = WhatsAppDownloadStrings(
        title: "Téléchargements WhatsApp",
        hubDescription: "Garde les fichiers WhatsApp de Téléchargements sous contrôle",
        intro: "Repère les fichiers dont macOS confirme la provenance WhatsApp. Le contenu et les discussions ne sont jamais lus.",
        automatic: "Nettoyer automatiquement",
        automaticCaption: "Vérifie une fois par jour et place dans la Corbeille les fichiers correspondants arrivés à échéance.",
        folder: "Dossier surveillé",
        accessReady: "Téléchargements est accessible",
        accessDenied: "RyzenStatus ne peut pas accéder à Téléchargements. Autorisez-le dans Fichiers et dossiers.",
        fileTypes: "Types de fichiers",
        image: "Images",
        video: "Vidéos",
        audio: "Audio et messages vocaux",
        document: "Documents",
        archive: "Archives",
        other: "Autres",
        retention: "Conserver pendant",
        retentionCaption: "Un fichier récemment modifié attend à nouveau toute la durée.",
        daysFormat: "%d jours",
        noFiles: "Aucun fichier WhatsApp confirmé dans Téléchargements.",
        selectRules: "Sélectionner selon mes règles",
        cleanSelectedFormat: "Placer %1$d dans la Corbeille · %2$@",
        keep: "Conserver",
        activity: "Activité",
        neverRun: "Aucun nettoyage effectué pour le moment.",
        lastRunFormat: "Dernier nettoyage %@ : %d fichiers · %@ · %d échecs",
        nextRunFormat: "Prochaine vérification automatique %@.",
        firstTitle: "Que faire des fichiers existants ?",
        firstMessageFormat: "%d fichiers existants correspondent déjà à vos règles. Choisissez de les inclure ou de ne gérer que les futurs téléchargements.",
        futureOnly: "Téléchargements futurs uniquement",
        includeExisting: "Inclure les fichiers existants",
        localNote: "Seules les métadonnées locales sont consultées. RyzenStatus ne lit ni les discussions ni le contenu des fichiers.",
        notificationTitle: "Nettoyage WhatsApp",
        notificationFormat: "%1$d fichiers (%2$@) placés dans la Corbeille. %3$d échecs.",
        manageButton: "Gérer…"
    )

    static let it = WhatsAppDownloadStrings(
        title: "Download di WhatsApp",
        hubDescription: "Tiene sotto controllo i file WhatsApp in Download",
        intro: "Trova i file che macOS conferma provenire da WhatsApp. Non legge mai contenuti o chat.",
        automatic: "Pulisci automaticamente",
        automaticCaption: "Controlla una volta al giorno e sposta nel Cestino i file corrispondenti oltre il limite.",
        folder: "Cartella monitorata",
        accessReady: "Download è accessibile",
        accessDenied: "RyzenStatus non può accedere a Download. Consenti l'accesso in File e cartelle.",
        fileTypes: "Tipi di file",
        image: "Immagini",
        video: "Video",
        audio: "Audio e messaggi vocali",
        document: "Documenti",
        archive: "Archivi",
        other: "Altro",
        retention: "Conserva per",
        retentionCaption: "I file modificati di recente attendono nuovamente l'intero periodo.",
        daysFormat: "%d giorni",
        noFiles: "Nessun file WhatsApp confermato in Download.",
        selectRules: "Seleziona con le mie regole",
        cleanSelectedFormat: "Sposta %1$d nel Cestino · %2$@",
        keep: "Conserva",
        activity: "Attività",
        neverRun: "Nessuna pulizia ancora eseguita.",
        lastRunFormat: "Ultima pulizia %@: %d file · %@ · %d non riusciti",
        nextRunFormat: "Prossimo controllo automatico %@.",
        firstTitle: "Cosa fare con i file esistenti?",
        firstMessageFormat: "%d file esistenti rispettano già le regole. Scegli se includerli o gestire solo i download futuri.",
        futureOnly: "Solo download futuri",
        includeExisting: "Includi i file esistenti",
        localNote: "Vengono controllati solo metadati locali. RyzenStatus non legge chat o contenuti dei file.",
        notificationTitle: "Pulizia WhatsApp",
        notificationFormat: "%1$d file (%2$@) spostati nel Cestino. %3$d non riusciti.",
        manageButton: "Gestisci…"
    )

    static let tr = WhatsAppDownloadStrings(
        title: "WhatsApp indirmeleri",
        hubDescription: "İndirilenler'deki WhatsApp dosyalarını kontrol altında tutar",
        intro: "macOS'in WhatsApp'tan geldiğini doğruladığı dosyaları bulur. İçerikler ve sohbetler asla okunmaz.",
        automatic: "Otomatik temizle",
        automaticCaption: "Günde bir kez denetler ve süresi dolan eşleşen dosyaları Çöp Sepeti'ne taşır.",
        folder: "İzlenen klasör",
        accessReady: "İndirilenler erişilebilir",
        accessDenied: "RyzenStatus İndirilenler'e erişemiyor. Dosyalar ve Klasörler'den izin verin.",
        fileTypes: "Dosya türleri",
        image: "Görseller",
        video: "Videolar",
        audio: "Ses ve sesli mesajlar",
        document: "Belgeler",
        archive: "Arşivler",
        other: "Diğer",
        retention: "Şu kadar sakla",
        retentionCaption: "Yakın zamanda düzenlenen dosyalar tam süreyi yeniden bekler.",
        daysFormat: "%d gün",
        noFiles: "İndirilenler'de doğrulanmış WhatsApp dosyası bulunamadı.",
        selectRules: "Kurallarıma göre seç",
        cleanSelectedFormat: "%1$d dosyayı Çöp Sepeti'ne taşı · %2$@",
        keep: "Sakla",
        activity: "Etkinlik",
        neverRun: "Henüz temizlik yapılmadı.",
        lastRunFormat: "Son temizlik %@: %d dosya · %@ · %d başarısız",
        nextRunFormat: "Sonraki otomatik denetim %@.",
        firstTitle: "Mevcut dosyalar ne olacak?",
        firstMessageFormat: "%d mevcut dosya kurallarınıza uyuyor. Bunları dahil etmeyi veya yalnızca gelecekteki indirmeleri yönetmeyi seçin.",
        futureOnly: "Yalnızca gelecekteki indirmeler",
        includeExisting: "Mevcut dosyaları dahil et",
        localNote: "Yalnızca yerel meta veriler incelenir. RyzenStatus sohbetleri veya dosya içeriklerini okumaz.",
        notificationTitle: "WhatsApp temizliği",
        notificationFormat: "%1$d dosya (%2$@) Çöp Sepeti'ne taşındı. %3$d başarısız.",
        manageButton: "Yönet…"
    )

    static let ru = WhatsAppDownloadStrings(
        title: "Загрузки WhatsApp",
        hubDescription: "Наводит порядок среди файлов WhatsApp в Загрузках",
        intro: "Находит файлы, происхождение из WhatsApp которых подтверждает macOS. Содержимое и чаты не читаются.",
        automatic: "Очищать автоматически",
        automaticCaption: "Раз в день проверяет и перемещает в Корзину подходящие файлы старше выбранного срока.",
        folder: "Отслеживаемая папка",
        accessReady: "Папка «Загрузки» доступна",
        accessDenied: "RyzenStatus не может открыть Загрузки. Разрешите доступ в разделе «Файлы и папки».",
        fileTypes: "Типы файлов",
        image: "Изображения",
        video: "Видео",
        audio: "Аудио и голосовые сообщения",
        document: "Документы",
        archive: "Архивы",
        other: "Другие",
        retention: "Хранить",
        retentionCaption: "Для недавно изменённых файлов срок начинается заново.",
        daysFormat: "%d дн.",
        noFiles: "Подтверждённых файлов WhatsApp в Загрузках нет.",
        selectRules: "Выбрать по моим правилам",
        cleanSelectedFormat: "Переместить %1$d в Корзину · %2$@",
        keep: "Сохранить",
        activity: "Активность",
        neverRun: "Очистка ещё не выполнялась.",
        lastRunFormat: "Последняя очистка %@: %d файлов · %@ · ошибок: %d",
        nextRunFormat: "Следующая автоматическая проверка %@.",
        firstTitle: "Что делать с существующими файлами?",
        firstMessageFormat: "%d существующих файлов уже подходят под правила. Включите их или управляйте только будущими загрузками.",
        futureOnly: "Только будущие загрузки",
        includeExisting: "Включить существующие файлы",
        localNote: "Проверяются только локальные метаданные. RyzenStatus не читает чаты и содержимое файлов.",
        notificationTitle: "Очистка WhatsApp",
        notificationFormat: "%1$d файлов (%2$@) перемещено в Корзину. Ошибок: %3$d.",
        manageButton: "Управление…"
    )

    static let ja = WhatsAppDownloadStrings(
        title: "WhatsAppのダウンロード",
        hubDescription: "ダウンロード内のWhatsAppファイルを整理します",
        intro: "macOSがWhatsApp由来と確認したファイルを検出します。内容やチャットは一切読みません。",
        automatic: "自動的に整理",
        automaticCaption: "1日1回確認し、期限を過ぎた対象ファイルをゴミ箱へ移動します。",
        folder: "監視フォルダ",
        accessReady: "ダウンロードにアクセスできます",
        accessDenied: "ダウンロードにアクセスできません。「ファイルとフォルダ」で許可してください。",
        fileTypes: "ファイルの種類",
        image: "画像",
        video: "ビデオ",
        audio: "音声とボイスメッセージ",
        document: "書類",
        archive: "アーカイブ",
        other: "その他",
        retention: "保存期間",
        retentionCaption: "最近編集したファイルは保存期間を最初から待ちます。",
        daysFormat: "%d日",
        noFiles: "確認済みのWhatsAppファイルはありません。",
        selectRules: "ルールに従って選択",
        cleanSelectedFormat: "%1$d件をゴミ箱へ · %2$@",
        keep: "保持",
        activity: "履歴",
        neverRun: "まだ整理を実行していません。",
        lastRunFormat: "前回の整理 %@：%d件 · %@ · 失敗%d件",
        nextRunFormat: "次回の自動確認は%@です。",
        firstTitle: "既存ファイルの扱い",
        firstMessageFormat: "既存の%d件がすでにルールに一致します。含めるか、今後のダウンロードだけを管理するか選んでください。",
        futureOnly: "今後のダウンロードのみ",
        includeExisting: "既存ファイルを含める",
        localNote: "ローカルのメタデータだけを確認します。チャットやファイル内容は読みません。",
        notificationTitle: "WhatsAppの整理",
        notificationFormat: "%1$d件（%2$@）をゴミ箱へ移動しました。失敗%3$d件。",
        manageButton: "管理…"
    )

    static let ko = WhatsAppDownloadStrings(
        title: "WhatsApp 다운로드",
        hubDescription: "다운로드 폴더의 WhatsApp 파일을 정리합니다",
        intro: "macOS가 WhatsApp에서 왔다고 확인한 파일을 찾습니다. 내용과 채팅은 읽지 않습니다.",
        automatic: "자동으로 정리",
        automaticCaption: "하루 한 번 확인하고 보관 기간이 지난 대상 파일을 휴지통으로 이동합니다.",
        folder: "감시 폴더",
        accessReady: "다운로드 폴더에 접근할 수 있음",
        accessDenied: "다운로드 폴더에 접근할 수 없습니다. 파일 및 폴더에서 허용하세요.",
        fileTypes: "파일 유형",
        image: "이미지",
        video: "비디오",
        audio: "오디오 및 음성 메시지",
        document: "문서",
        archive: "압축 파일",
        other: "기타",
        retention: "보관 기간",
        retentionCaption: "최근 편집한 파일은 전체 보관 기간을 다시 기다립니다.",
        daysFormat: "%d일",
        noFiles: "확인된 WhatsApp 파일이 없습니다.",
        selectRules: "내 규칙으로 선택",
        cleanSelectedFormat: "%1$d개를 휴지통으로 이동 · %2$@",
        keep: "보관",
        activity: "활동",
        neverRun: "아직 정리한 기록이 없습니다.",
        lastRunFormat: "마지막 정리 %@: %d개 · %@ · 실패 %d개",
        nextRunFormat: "다음 자동 확인 %@.",
        firstTitle: "기존 파일은 어떻게 할까요?",
        firstMessageFormat: "기존 파일 %d개가 이미 규칙에 맞습니다. 포함하거나 향후 다운로드만 관리하도록 선택하세요.",
        futureOnly: "향후 다운로드만",
        includeExisting: "기존 파일 포함",
        localNote: "로컬 메타데이터만 확인합니다. 채팅이나 파일 내용은 읽지 않습니다.",
        notificationTitle: "WhatsApp 정리",
        notificationFormat: "%1$d개(%2$@)를 휴지통으로 이동했습니다. %3$d개 실패.",
        manageButton: "관리…"
    )

    static let zhHans = WhatsAppDownloadStrings(
        title: "WhatsApp 下载",
        hubDescription: "管理下载文件夹中的 WhatsApp 文件",
        intro: "查找经 macOS 确认为来自 WhatsApp 的文件。绝不读取文件内容或聊天。",
        automatic: "自动清理",
        automaticCaption: "每天检查一次，并将超过期限的匹配文件移到废纸篓。",
        folder: "监控的文件夹",
        accessReady: "可以访问下载文件夹",
        accessDenied: "RyzenStatus 无法访问下载文件夹。请在「文件与文件夹」中允许访问。",
        fileTypes: "文件类型",
        image: "图像",
        video: "视频",
        audio: "音频和语音消息",
        document: "文稿",
        archive: "压缩包",
        other: "其他",
        retention: "保留时间",
        retentionCaption: "最近编辑过的文件会重新等待完整保留期。",
        daysFormat: "%d 天",
        noFiles: "下载文件夹中没有确认的 WhatsApp 文件。",
        selectRules: "按我的规则选择",
        cleanSelectedFormat: "将 %1$d 个移到废纸篓 · %2$@",
        keep: "保留",
        activity: "活动",
        neverRun: "尚未运行清理。",
        lastRunFormat: "上次清理 %@：%d 个文件 · %@ · %d 个失败",
        nextRunFormat: "下次自动检查 %@。",
        firstTitle: "如何处理现有文件？",
        firstMessageFormat: "已有 %d 个文件符合规则。请选择包括它们，或仅管理未来下载。",
        futureOnly: "仅未来下载",
        includeExisting: "包括现有文件",
        localNote: "只检查本地元数据。RyzenStatus 绝不读取聊天或文件内容。",
        notificationTitle: "WhatsApp 清理",
        notificationFormat: "%1$d 个文件（%2$@）已移到废纸篓。%3$d 个失败。",
        manageButton: "管理…"
    )

    static let zhTW = WhatsAppDownloadStrings(
        title: "WhatsApp 下載項目",
        hubDescription: "管理下載項目中的 WhatsApp 檔案",
        intro: "尋找經 macOS 確認來自 WhatsApp 的檔案。絕不讀取檔案內容或對話。",
        automatic: "自動清理",
        automaticCaption: "每天檢查一次，並將超過期限的相符檔案移至垃圾桶。",
        folder: "監察的資料夾",
        accessReady: "可以取用下載項目",
        accessDenied: "RyzenStatus 無法取用下載項目。請在「檔案和檔案夾」允許取用。",
        fileTypes: "檔案類型",
        image: "圖片",
        video: "影片",
        audio: "音訊和語音訊息",
        document: "文件",
        archive: "壓縮檔",
        other: "其他",
        retention: "保留時間",
        retentionCaption: "最近編輯過的檔案會重新等待完整保留期。",
        daysFormat: "%d 天",
        noFiles: "下載項目中沒有已確認的 WhatsApp 檔案。",
        selectRules: "依我的規則選擇",
        cleanSelectedFormat: "將 %1$d 個移至垃圾桶 · %2$@",
        keep: "保留",
        activity: "活動",
        neverRun: "尚未執行清理。",
        lastRunFormat: "上次清理 %@：%d 個檔案 · %@ · %d 個失敗",
        nextRunFormat: "下次自動檢查 %@。",
        firstTitle: "如何處理現有檔案？",
        firstMessageFormat: "已有 %d 個檔案符合規則。請選擇包括它們，或只管理日後下載。",
        futureOnly: "只限日後下載",
        includeExisting: "包括現有檔案",
        localNote: "只檢查本機中繼資料。RyzenStatus 絕不讀取對話或檔案內容。",
        notificationTitle: "WhatsApp 清理",
        notificationFormat: "%1$d 個檔案（%2$@）已移至垃圾桶。%3$d 個失敗。",
        manageButton: "管理…"
    )

    static let zhHK = WhatsAppDownloadStrings(
        title: "WhatsApp 下載項目",
        hubDescription: "管理下載項目中的 WhatsApp 檔案",
        intro: "尋找經 macOS 確認來自 WhatsApp 的檔案。絕不讀取檔案內容或對話。",
        automatic: "自動清理",
        automaticCaption: "每天檢查一次，並將超過期限的相符檔案移至垃圾桶。",
        folder: "監察的資料夾",
        accessReady: "可以取用下載項目",
        accessDenied: "RyzenStatus 無法取用下載項目。請在「檔案和資料夾」允許取用。",
        fileTypes: "檔案類型",
        image: "圖片",
        video: "影片",
        audio: "音訊和語音訊息",
        document: "文件",
        archive: "壓縮檔",
        other: "其他",
        retention: "保留時間",
        retentionCaption: "最近編輯過的檔案會重新等待完整保留期。",
        daysFormat: "%d 日",
        noFiles: "下載項目中沒有已確認的 WhatsApp 檔案。",
        selectRules: "依我的規則選擇",
        cleanSelectedFormat: "將 %1$d 個移至垃圾桶 · %2$@",
        keep: "保留",
        activity: "活動",
        neverRun: "尚未執行清理。",
        lastRunFormat: "上次清理 %@：%d 個檔案 · %@ · %d 個失敗",
        nextRunFormat: "下次自動檢查 %@。",
        firstTitle: "如何處理現有檔案？",
        firstMessageFormat: "已有 %d 個檔案符合規則。請選擇包括它們，或只管理日後下載。",
        futureOnly: "只限日後下載",
        includeExisting: "包括現有檔案",
        localNote: "只檢查本機中繼資料。RyzenStatus 絕不讀取對話或檔案內容。",
        notificationTitle: "WhatsApp 清理",
        notificationFormat: "%1$d 個檔案（%2$@）已移至垃圾桶。%3$d 個失敗。",
        manageButton: "管理…"
    )

    static let sk = WhatsAppDownloadStrings(
        title: "Stiahnuté z WhatsAppu",
        hubDescription: "Udržiava súbory z WhatsAppu v Stiahnutých súboroch pod kontrolou",
        intro: "Nájde súbory, o ktorých macOS potvrdzuje, že pochádzajú z WhatsAppu. Obsah súborov ani chaty sa nikdy nečítajú.",
        automatic: "Upratovať automaticky",
        automaticCaption: "Raz denne skontroluje priečinok a zodpovedajúce súbory staršie ako váš limit presunie do Koša.",
        folder: "Sledovaný priečinok",
        accessReady: "Stiahnuté súbory sú prístupné",
        accessDenied: "RyzenStatus nemá prístup k Stiahnutým súborom. Povoľte ho v časti Súbory a priečinky.",
        fileTypes: "Typy súborov",
        image: "Obrázky",
        video: "Videá",
        audio: "Zvuk a hlasové správy",
        document: "Dokumenty",
        archive: "Archívy",
        other: "Ostatné",
        retention: "Ponechať",
        retentionCaption: "Nedávno upravené súbory čakajú znova celé obdobie.",
        daysFormat: "%d d",
        noFiles: "V Stiahnutých súboroch sa nenašli žiadne potvrdené súbory z WhatsAppu.",
        selectRules: "Vybrať podľa mojich pravidiel",
        cleanSelectedFormat: "Presunúť do Koša (%1$d) · %2$@",
        keep: "Ponechať",
        activity: "Aktivita",
        neverRun: "Zatiaľ neprebehlo žiadne upratovanie.",
        lastRunFormat: "Posledné upratovanie %@: súbory: %d · %@ · zlyhania: %d",
        nextRunFormat: "Ďalšia automatická kontrola %@.",
        firstTitle: "Čo s existujúcimi súbormi?",
        firstMessageFormat: "Vašim pravidlám už zodpovedá existujúcich súborov: %d. Vyberte, či ich môže automatizácia spravovať, alebo iba budúce stiahnuté súbory.",
        futureOnly: "Iba budúce stiahnuté súbory",
        includeExisting: "Zahrnúť existujúce súbory",
        localNote: "Kontrolujú sa iba miestne metadáta súborov. RyzenStatus nikdy nečíta chaty ani obsah súborov.",
        notificationTitle: "Upratovanie WhatsAppu",
        notificationFormat: "Do Koša presunuté súbory: %1$d (%2$@). Zlyhania: %3$d.",
        manageButton: "Spravovať…"
    )

    static let uk = WhatsAppDownloadStrings(
        title: "Завантаження WhatsApp",
        hubDescription: "Тримає під контролем файли WhatsApp у папці «Викачане»",
        intro: "Знаходить файли, які, за підтвердженням macOS, надійшли з WhatsApp. Вміст файлів і чати ніколи не читаються.",
        automatic: "Прибирати автоматично",
        automaticCaption: "Перевіряє раз на день і переміщує відповідні файли, старші за ваш ліміт, у Смітник.",
        folder: "Відстежувана папка",
        accessReady: "Папка «Викачане» доступна",
        accessDenied: "RyzenStatus не має доступу до папки «Викачане». Дозвольте його в розділі «Файли та папки».",
        fileTypes: "Типи файлів",
        image: "Зображення",
        video: "Відео",
        audio: "Аудіо та голосові повідомлення",
        document: "Документи",
        archive: "Архіви",
        other: "Інше",
        retention: "Зберігати",
        retentionCaption: "Нещодавно змінені файли знову чекають повний термін.",
        daysFormat: "%d дн.",
        noFiles: "У папці «Викачане» не знайдено підтверджених файлів WhatsApp.",
        selectRules: "Вибрати за моїми правилами",
        cleanSelectedFormat: "Перемістити в Смітник (%1$d) · %2$@",
        keep: "Залишити",
        activity: "Активність",
        neverRun: "Прибирання ще не запускалося.",
        lastRunFormat: "Останнє прибирання %@: файлів: %d · %@ · збоїв: %d",
        nextRunFormat: "Наступна автоматична перевірка %@.",
        firstTitle: "А що з наявними файлами?",
        firstMessageFormat: "Наявних файлів, що вже відповідають вашим правилам: %d. Виберіть, чи може автоматизація керувати ними, чи лише майбутніми завантаженнями.",
        futureOnly: "Лише майбутні завантаження",
        includeExisting: "Включити наявні файли",
        localNote: "Перевіряються лише локальні метадані файлів. RyzenStatus ніколи не читає чати чи вміст файлів.",
        notificationTitle: "Прибирання WhatsApp",
        notificationFormat: "Переміщено в Смітник файлів: %1$d (%2$@). Збоїв: %3$d.",
        manageButton: "Керувати…"
    )
}
