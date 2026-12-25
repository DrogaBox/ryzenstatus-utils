// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The switch that lets a Radeon encode recordings in HEVC.
struct RecorderHEVCStrings {
    let toggle: String
    let caption: String
    /// Why the switch is off and dimmed, in the place of the caption.
    let missing: String
    let notActive: String
    let failed: String

    func caption(for hevc: RadeonVideoEngine.HEVC) -> String {
        switch hevc {
        case .ready: return caption
        case .missing: return missing
        case .notActive: return notActive
        case .failed: return failed
        }
    }

    static func localized(_ language: AppLanguage) -> RecorderHEVCStrings {
        switch language {
        case .enUS: return .init(
            toggle: "Record in HEVC",
            caption: "Makes smaller files. H.264 is used where the graphics card cannot do it.",
            missing: "The GPU package is missing or out of date. Open the RyzenStatus GPU installer from the DMG, install Encoding fix and restart. Until then, H.264 is used.",
            notActive: "Encoding fix, from the GPU package, is not active on this Mac. H.264 is used.",
            failed: "The graphics card’s video encoder has failed since the Mac started. Until you restart it, recordings use H.264 on the processor.")
        case .ptBR: return .init(
            toggle: "Gravar em HEVC",
            caption: "Gera arquivos menores. O H.264 é usado quando a placa de vídeo não consegue.",
            missing: "O pacote de GPU não está instalado ou está desatualizado. Abra o instalador de GPU do RyzenStatus no DMG, instale Encoding fix e reinicie o Mac. Até lá, o H.264 é usado.",
            notActive: "O Encoding fix, do pacote de GPU, não está ativo neste Mac. O H.264 é usado.",
            failed: "O codificador de vídeo da placa de vídeo falhou desde que o Mac foi ligado. Até você reiniciar, as gravações usam H.264 no processador.")
        case .tr: return .init(
            toggle: "HEVC ile kaydet",
            caption: "Daha küçük dosyalar oluşturur. Ekran kartının yapamadığı durumlarda H.264 kullanılır.",
            missing: "GPU paketi yüklü değil ya da güncel değil. DMG'den RyzenStatus GPU yükleyicisini açın, Encoding fix'i kurun ve Mac'i yeniden başlatın. O zamana kadar H.264 kullanılır.",
            notActive: "GPU paketindeki Encoding fix bu Mac'te etkin değil. H.264 kullanılır.",
            failed: "Mac açıldığından beri ekran kartının video kodlayıcısı hata verdi. Yeniden başlatana kadar kayıtlar işlemcide H.264 ile yapılır.")
        case .ru: return .init(
            toggle: "Записывать в HEVC",
            caption: "Файлы получаются меньше. Если видеокарта не справляется, используется H.264.",
            missing: "Пакет GPU не установлен или устарел. Откройте установщик RyzenStatus GPU из DMG, установите Encoding fix и перезагрузите Mac. До этого используется H.264.",
            notActive: "Encoding fix из пакета GPU не работает на этом Mac. Используется H.264.",
            failed: "С момента включения Mac видеокодер видеокарты дал сбой. До перезагрузки записи кодируются процессором в H.264.")
        case .es: return .init(
            toggle: "Grabar en HEVC",
            caption: "Los archivos ocupan menos. Se usa H.264 cuando la tarjeta gráfica no puede hacerlo.",
            missing: "El paquete de GPU falta o está desactualizado. Abre el instalador de GPU de RyzenStatus desde el DMG, instala Encoding fix y reinicia el Mac. Hasta entonces se usa H.264.",
            notActive: "Encoding fix, del paquete de GPU, no está activo en este Mac. Se usa H.264.",
            failed: "El codificador de video de la tarjeta gráfica falló desde que se encendió el Mac. Hasta que lo reinicies, las grabaciones usan H.264 en el procesador.")
        case .de: return .init(
            toggle: "In HEVC aufnehmen",
            caption: "Erzeugt kleinere Dateien. Wo die Grafikkarte das nicht kann, wird H.264 verwendet.",
            missing: "Das GPU-Paket fehlt oder ist veraltet. Öffne den RyzenStatus-GPU-Installer aus dem DMG, installiere Encoding fix und starte den Mac neu. Bis dahin wird H.264 verwendet.",
            notActive: "Encoding fix aus dem GPU-Paket ist auf diesem Mac nicht aktiv. H.264 wird verwendet.",
            failed: "Der Video-Encoder der Grafikkarte ist seit dem Start des Mac ausgefallen. Bis zum Neustart wird mit H.264 auf dem Prozessor aufgenommen.")
        case .fr: return .init(
            toggle: "Enregistrer en HEVC",
            caption: "Crée des fichiers plus petits. H.264 est utilisé quand la carte graphique ne peut pas le faire.",
            missing: "Le paquet GPU est absent ou n’est pas à jour. Ouvrez l’installateur GPU de RyzenStatus depuis le DMG, installez Encoding fix, puis redémarrez le Mac. En attendant, H.264 est utilisé.",
            notActive: "Encoding fix, du paquet GPU, n’est pas actif sur ce Mac. H.264 est utilisé.",
            failed: "L’encodeur vidéo de la carte graphique a eu une panne depuis le démarrage du Mac. Jusqu’au redémarrage, les enregistrements utilisent H.264 sur le processeur.")
        case .it: return .init(
            toggle: "Registra in HEVC",
            caption: "Crea file più piccoli. Quando la scheda grafica non può farlo, si usa H.264.",
            missing: "Il pacchetto GPU manca o non è aggiornato. Apri l’installer GPU di RyzenStatus dal DMG, installa Encoding fix e riavvia il Mac. Fino ad allora si usa H.264.",
            notActive: "Encoding fix, del pacchetto GPU, non è attivo su questo Mac. Si usa H.264.",
            failed: "Il codificatore video della scheda grafica ha avuto un errore dall’avvio del Mac. Finché non lo riavvii, le registrazioni usano H.264 sul processore.")
        case .ja: return .init(
            toggle: "HEVCで録画",
            caption: "ファイルが小さくなります。グラフィックカードが対応できない場合はH.264を使います。",
            missing: "GPU パッケージがインストールされていないか、古くなっています。DMG から RyzenStatus GPU インストーラを開き、Encoding fix をインストールしてから Mac を再起動してください。それまではH.264を使います。",
            notActive: "GPU パッケージの Encoding fix がこの Mac で動作していません。H.264を使います。",
            failed: "Mac の起動後に、グラフィックカードのビデオエンコーダで障害が発生しました。Mac を再起動するまで、録画にはプロセッサによるH.264を使います。")
        case .ko: return .init(
            toggle: "HEVC로 녹화",
            caption: "파일이 더 작아집니다. 그래픽 카드가 처리할 수 없으면 H.264를 사용합니다.",
            missing: "GPU 패키지가 없거나 오래되었습니다. DMG에서 RyzenStatus GPU 설치 프로그램을 열고 Encoding fix를 설치한 다음 Mac을 재시작하십시오. 그때까지 H.264를 사용합니다.",
            notActive: "GPU 패키지의 Encoding fix가 이 Mac에서 활성화되어 있지 않습니다. H.264를 사용합니다.",
            failed: "Mac이 시동된 이후 그래픽 카드의 비디오 인코더에 오류가 발생했습니다. Mac을 재시작할 때까지 프로세서에서 H.264로 녹화합니다.")
        case .zhHans: return .init(
            toggle: "以 HEVC 录制",
            caption: "生成更小的文件。显卡无法处理时使用 H.264。",
            missing: "GPU 软件包未安装或已过期。请从 DMG 打开 RyzenStatus GPU 安装程序，安装 Encoding fix 后重新启动 Mac。在此之前使用 H.264。",
            notActive: "GPU 软件包中的 Encoding fix 在这台 Mac 上未启用。使用 H.264。",
            failed: "自 Mac 启动以来，显卡的视频编码器出现过故障。重新启动 Mac 之前，录制由处理器以 H.264 编码。")
        case .zhTW: return .init(
            toggle: "以 HEVC 錄製",
            caption: "產生較小的檔案。顯示卡無法處理時使用 H.264。",
            missing: "GPU 套件未安裝或已過期。請從 DMG 開啟 RyzenStatus GPU 安裝程式，安裝 Encoding fix 後重新啟動 Mac。在此之前使用 H.264。",
            notActive: "GPU 套件中的 Encoding fix 在這部 Mac 上未啟用。使用 H.264。",
            failed: "自 Mac 啟動以來，顯示卡的視訊編碼器發生過故障。重新啟動 Mac 之前，錄製由處理器以 H.264 編碼。")
        case .zhHK: return .init(
            toggle: "以 HEVC 錄製",
            caption: "產生較小的檔案。顯示卡無法處理時會使用 H.264。",
            missing: "GPU 套件未安裝或已過期。請從 DMG 開啟 RyzenStatus GPU 安裝程式，安裝 Encoding fix 後重新啟動 Mac。在此之前會使用 H.264。",
            notActive: "GPU 套件中的 Encoding fix 在此 Mac 上未啟用。會使用 H.264。",
            failed: "自 Mac 啟動以來，顯示卡的影片編碼器曾發生故障。重新啟動 Mac 之前，錄製會由處理器以 H.264 編碼。")
        case .sk: return .init(
            toggle: "Nahrávať v HEVC",
            caption: "Vytvára menšie súbory. Ak to grafická karta nedokáže, použije sa H.264.",
            missing: "Balík GPU chýba alebo je zastaraný. Otvorte inštalátor RyzenStatus GPU z DMG, nainštalujte Encoding fix a reštartujte Mac. Dovtedy sa použije H.264.",
            notActive: "Encoding fix z balíka GPU nie je na tomto Macu aktívny. Použije sa H.264.",
            failed: "Kodér videa grafickej karty od spustenia Macu zlyhal. Kým ho nereštartujete, nahrávky používajú H.264 na procesore.")
        case .uk: return .init(
            toggle: "Записувати у HEVC",
            caption: "Файли виходять меншими. Якщо відеокарта не може цього зробити, використовується H.264.",
            missing: "Пакет GPU не встановлено або він застарів. Відкрийте інсталятор RyzenStatus GPU з DMG, встановіть Encoding fix і перезавантажте Mac. До того часу використовується H.264.",
            notActive: "Encoding fix із пакета GPU не працює на цьому Mac. Використовується H.264.",
            failed: "Відеокодер відеокарти дав збій від часу запуску Mac. До перезавантаження записи кодуються процесором у H.264.")
        }
    }
}
