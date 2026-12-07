// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The theater: the names of its sixteen things and a line on what each
/// does, alone or in a chain, in the order of `NotchMascotAccessory.theaterItems`.
struct NotchMascotTheaterStrings {
    let items: [String]
    let gags: [String]

    static let itemCount = 16

    static var order: [NotchMascotAccessory] { NotchMascotAccessory.theaterItems }

    func name(of accessory: NotchMascotAccessory) -> String? {
        Self.order.firstIndex(of: accessory).flatMap { $0 < items.count ? items[$0] : nil }
    }

    func gag(of accessory: NotchMascotAccessory) -> String? {
        Self.order.firstIndex(of: accessory).flatMap { $0 < gags.count ? gags[$0] : nil }
    }

    var isComplete: Bool {
        items.count == Self.itemCount && gags.count == Self.itemCount
            && items.allSatisfy { !$0.isEmpty } && gags.allSatisfy { !$0.isEmpty }
    }
}

extension FeatureStrings {
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    static func notchMascotTheater(_ language: AppLanguage) -> NotchMascotTheaterStrings {
        switch language {
        case .enUS:
            return .init(items: ["Spotlight", "Clapperboard", "Drama Masks", "Tomato", "Rose Bouquet", "Conductor’s Baton",
                                 "Metronome", "Marionette", "Magic Hat", "Fog Machine", "Thunder Sheet", "Castanets",
                                 "Opera Glasses", "Gramophone", "Unicycle", "Phantom Mask"],
                         gags: ["Sweeps the stage, finds itself, takes a bow.", "TAKE 1… ACTION! A CLACK for a friend.",
                                "Laughs, cries, laughs. A tickle helps.", "Juggled, juggled… SPLAT. Own head.",
                                "A sniff, a sneeze, petals everywhere.", "A crescendo, and the whole band joins in.",
                                "Tick, tock, tick… zzz.", "Copies its holder. Then the other way round.",
                                "A tap, and out hops a rabbit. Usually.", "Fog rolls in. Where did everyone go?",
                                "One shake: thunder! Scares its own holder.", "Clack-clack, a stamp, OLÉ! Answers back.",
                                "Looks far, far away… finds the pointer.", "Wind it up. Hears a tune, plays it louder.",
                                "Wobble, wobble… saved it! Mostly.", "A swirl of a cape that isn’t there. Gone."])
        case .es:
            return .init(items: ["Reflector", "Claqueta", "Máscaras de teatro", "Tomate", "Ramo de rosas", "Batuta",
                                 "Metrónomo", "Marioneta", "Sombrero de mago", "Máquina de humo", "Chapa de truenos",
                                 "Castañuelas", "Binoculares de ópera", "Gramófono", "Monociclo", "Máscara del fantasma"],
                         gags: ["Recorre el escenario, se encuentra y hace una reverencia.",
                                "TOMA 1… ¡ACCIÓN! Un CLAC para un amigo.", "Ríe, llora, ríe. Unas cosquillas ayudan.",
                                "Malabares, malabares… ¡SPLAT! En la cabeza.", "Un olfateo, un estornudo, pétalos por todos lados.",
                                "Un crescendo, y toda la banda se suma.", "Tic, tac, tic… zzz.",
                                "Imita a quien la sostiene. Después, al revés.", "Un toque, y sale un conejo. Casi siempre.",
                                "Llega la niebla. ¿Dónde se metieron todos?", "Una sacudida: ¡trueno! Asusta al que la sostiene.",
                                "Clac-clac, un zapateo, ¡olé! Y contesta.", "Mira lejos, muy lejos… y encuentra el puntero.",
                                "Se le da cuerda. Oye una melodía y la toca más fuerte.", "Se tambalea, se tambalea… ¡se salvó! Casi.",
                                "Gira una capa que no existe. Y desaparece."])
        case .ptBR:
            return .init(items: ["Holofote", "Claquete", "Máscaras de teatro", "Tomate", "Buquê de rosas", "Batuta",
                                 "Metrônomo", "Marionete", "Cartola de mágico", "Máquina de fumaça", "Folha de trovão",
                                 "Castanholas", "Binóculo de ópera", "Gramofone", "Monociclo", "Máscara do fantasma"],
                         gags: ["Varre o palco, se encontra e faz uma reverência.", "TOMADA 1… AÇÃO! Um CLAQUE para um amigo.",
                                "Ri, chora, ri. Umas cócegas ajudam.", "Malabarismo, malabarismo… SPLAT! Na própria cabeça.",
                                "Uma cheirada, um espirro, pétalas por todo lado.", "Um crescendo, e a banda inteira entra junto.",
                                "Tique, taque, tique… zzz.", "Imita quem a segura. Depois, o contrário.",
                                "Um toque, e sai um coelho. Quase sempre.", "A névoa chega. Cadê todo mundo?",
                                "Uma sacudida: trovão! Assusta quem a segura.", "Tac-tac, uma batida de pé, olé! E responde.",
                                "Olha longe, bem longe… e acha o ponteiro.", "Dá corda. Ouve uma música e toca mais alto.",
                                "Balança, balança… salvou! Quase.", "Gira uma capa que não existe. E some."])
        case .de:
            return .init(items: ["Scheinwerfer", "Filmklappe", "Theatermasken", "Tomate", "Rosenstrauß", "Taktstock",
                                 "Metronom", "Marionette", "Zauberhut", "Nebelmaschine", "Donnerblech", "Kastagnetten",
                                 "Opernglas", "Grammofon", "Einrad", "Phantommaske"],
                         gags: ["Sucht die Bühne ab, findet sich selbst, verbeugt sich.",
                                "KLAPPE 1… UND ACTION! Ein KLACK für Freunde.", "Lacht, weint, lacht. Kitzeln hilft.",
                                "Jongliert, jongliert… PLATSCH. Auf den eigenen Kopf.", "Schnuppern, niesen, überall Blütenblätter.",
                                "Ein Crescendo, und das ganze Orchester spielt mit.", "Tick, tack, tick… zzz.",
                                "Macht alles nach. Dann umgekehrt.", "Ein Tippen, und ein Hase hüpft heraus. Meistens.",
                                "Nebel zieht auf. Wo sind denn alle hin?", "Einmal schütteln: Donner! Erschreckt den, der es hält.",
                                "Klack-klack, ein Stampfen, olé! Und eine Antwort.", "Schaut weit, weit weg… und findet den Mauszeiger.",
                                "Aufziehen. Hört eine Melodie und spielt sie lauter.", "Wackel, wackel… gerettet! Meistens.",
                                "Schwingt einen Umhang, den es nicht gibt. Weg."])
        case .fr:
            return .init(items: ["Projecteur", "Clap de cinéma", "Masques de théâtre", "Tomate", "Bouquet de roses",
                                 "Baguette de chef", "Métronome", "Marionnette", "Chapeau de magicien", "Machine à fumée",
                                 "Tôle à tonnerre", "Castagnettes", "Jumelles de théâtre", "Gramophone", "Monocycle",
                                 "Masque du fantôme"],
                         gags: ["Balaie la scène, se trouve, et salue.", "PRISE 1… ACTION ! Un CLAC pour un ami.",
                                "Rit, pleure, rit. Une chatouille aide.", "Jonglée, jonglée… SPLAT. Sur sa propre tête.",
                                "On renifle, on éternue, des pétales partout.", "Un crescendo, et tout l’orchestre suit.",
                                "Tic, tac, tic… zzz.", "Imite qui la tient. Puis l’inverse.",
                                "Un petit coup, et un lapin en sort. D’habitude.", "Le brouillard monte. Où sont passés les autres ?",
                                "Une secousse : le tonnerre ! Son porteur sursaute.", "Clac-clac, un coup de talon, olé ! Et ça répond.",
                                "Regarde loin, très loin… et trouve le pointeur.", "Un tour de manivelle. Entend un air, le joue plus fort.",
                                "Ça vacille, ça vacille… rattrapé ! Presque.", "Fait tournoyer une cape qui n’existe pas. Disparu."])
        case .it:
            return .init(items: ["Riflettore", "Ciak", "Maschere teatrali", "Pomodoro", "Mazzo di rose",
                                 "Bacchetta da direttore", "Metronomo", "Marionetta", "Cilindro da mago", "Macchina del fumo",
                                 "Lastra del tuono", "Nacchere", "Binocolo da teatro", "Grammofono", "Monociclo",
                                 "Maschera del fantasma"],
                         gags: ["Spazza il palco, si trova e fa un inchino.", "CIAK 1… AZIONE! Un CLAC per un amico.",
                                "Ride, piange, ride. Il solletico aiuta.", "Giocoleria, giocoleria… SPLAT. Sulla propria testa.",
                                "Un’annusata, uno starnuto, petali ovunque.", "Un crescendo, e tutta l’orchestra attacca.",
                                "Tic, tac, tic… zzz.", "Imita chi la tiene. Poi il contrario.",
                                "Un colpetto, e salta fuori un coniglio. Di solito.", "Arriva la nebbia. Dove sono finiti tutti?",
                                "Una scossa: tuono! Spaventa chi la tiene.", "Clac-clac, un colpo di tacco, olé! E risponde.",
                                "Guarda lontano, lontanissimo… e trova il puntatore.", "Si carica. Sente una melodia e la suona più forte.",
                                "Traballa, traballa… salvo! Quasi.", "Fa volteggiare un mantello che non c’è. Sparito."])
        case .sk:
            return .init(items: ["Reflektor", "Filmová klapka", "Divadelné masky", "Paradajka", "Kytica ruží",
                                 "Dirigentská taktovka", "Metronóm", "Marioneta", "Kúzelnícky klobúk", "Dymostroj",
                                 "Hromový plech", "Kastanety", "Divadelné kukátko", "Gramofón", "Jednokolka", "Maska fantóma"],
                         gags: ["Prečesáva javisko, nájde sa a ukloní sa.", "ZÁBER 1… AKCIA! KLAP pre kamaráta.",
                                "Smeje sa, plače, smeje sa. Šteklenie pomáha.", "Žonglovanie, žonglovanie… PLESK. Na vlastnú hlavu.",
                                "Privoňať, kýchnuť, všade lupene.", "Crescendo, a pridá sa celý orchester.",
                                "Tik, tak, tik… chrr.", "Napodobňuje toho, kto ju drží. Potom naopak.",
                                "Ťuknutie a vyskočí zajac. Väčšinou.", "Prichádza hmla. Kam sa všetci podeli?",
                                "Jedno zatrasenie: hrom! Vyľaká toho, kto ho drží.", "Klap-klap, dupnutie, olé! A odpovie.",
                                "Pozerá ďaleko, ďaleko… a nájde kurzor.", "Natiahne sa. Začuje melódiu a zahrá ju hlasnejšie.",
                                "Kýve sa, kýve… zachránené! Skoro.", "Zatočí plášťom, ktorý neexistuje. A je preč."])
        case .uk:
            return .init(items: ["Прожектор", "Кінохлопавка", "Театральні маски", "Помідор", "Букет троянд",
                                 "Диригентська паличка", "Метроном", "Маріонетка", "Капелюх фокусника", "Димова машина",
                                 "Громовий лист", "Кастаньєти", "Театральний бінокль", "Грамофон", "Моноцикл", "Маска привида"],
                         gags: ["Обшукує сцену, знаходить себе й вклоняється.", "ДУБЛЬ 1… МОТОР! КЛАЦ для друга.",
                                "Сміється, плаче, сміється. Лоскіт допомагає.", "Жонглювання, жонглювання… ЛЯП. Собі на голову.",
                                "Понюхати, чхнути — і всюди пелюстки.", "Крещендо — і весь оркестр підхоплює.",
                                "Тік, так, тік… хррр.", "Повторює за власником. А потім навпаки.",
                                "Легкий стук — і вистрибує кролик. Зазвичай.", "Насувається туман. Куди всі поділися?",
                                "Один струс — грім! Лякає того, хто тримає.", "Клац-клац, тупіт, оле! І відповідає.",
                                "Дивиться далеко-далеко… і знаходить курсор.", "Заводиться. Чує мелодію й грає її гучніше.",
                                "Хитається, хитається… врятовано! Майже.", "Змахує плащем, якого немає. І зникає."])
        case .ru:
            return .init(items: ["Прожектор", "Кинохлопушка", "Театральные маски", "Помидор", "Букет роз",
                                 "Дирижёрская палочка", "Метроном", "Марионетка", "Шляпа фокусника", "Дым-машина",
                                 "Громовой лист", "Кастаньеты", "Театральный бинокль", "Граммофон", "Моноцикл", "Маска призрака"],
                         gags: ["Обшаривает сцену, находит себя и кланяется.", "ДУБЛЬ 1… МОТОР! ХЛОП для друга.",
                                "Смеётся, плачет, смеётся. Щекотка помогает.", "Жонглирует, жонглирует… ШЛЁП. Себе на голову.",
                                "Понюхать, чихнуть — и повсюду лепестки.", "Крещендо — и весь оркестр подхватывает.",
                                "Тик, так, тик… хррр.", "Повторяет за хозяином. А потом наоборот.",
                                "Лёгкий стук — и выпрыгивает кролик. Обычно.", "Наползает туман. Куда все подевались?",
                                "Одна встряска — гром! Пугает того, кто держит.", "Щёлк-щёлк, притоп, оле! И отвечает.",
                                "Смотрит далеко-далеко… и находит курсор.", "Заводится. Слышит мелодию и играет её громче.",
                                "Шатается, шатается… спасено! Почти.", "Взмахивает плащом, которого нет. И исчезает."])
        case .tr:
            return .init(items: ["Spot ışığı", "Klaket", "Tiyatro maskeleri", "Domates", "Gül buketi", "Orkestra şefi çubuğu",
                                 "Metronom", "Kukla", "Sihirbaz şapkası", "Sis makinesi", "Gök gürültüsü sacı", "Kastanyet",
                                 "Opera dürbünü", "Gramofon", "Tek teker", "Fantom maskesi"],
                         gags: ["Sahneyi tarar, kendini bulur, reverans yapar.", "ÇEKİM 1… MOTOR! Bir arkadaşa ŞAK.",
                                "Güler, ağlar, güler. Gıdıklamak işe yarar.", "Hokkabazlık, hokkabazlık… ŞLAP. Kendi kafasına.",
                                "Bir koklama, bir hapşırık, her yer taç yaprağı.", "Bir crescendo, bütün orkestra katılır.",
                                "Tik, tak, tik… zzz.", "Tutanı taklit eder. Sonra tam tersi.",
                                "Bir dokunuş ve bir tavşan fırlar. Genelde.", "Sis çöker. Herkes nereye kayboldu?",
                                "Bir sallayış: gök gürültüsü! Tutanı korkutur.", "Şak-şak, bir tepinme, ole! Ve karşılık verir.",
                                "Uzaklara, çok uzaklara bakar… ve imleci bulur.", "Kurulur. Bir melodi duyar, daha yüksek çalar.",
                                "Sallanır, sallanır… kurtardı! Neredeyse.", "Olmayan bir pelerini savurur. Kayboldu."])
        case .ja:
            return .init(items: ["スポットライト", "カチンコ", "演劇の仮面", "トマト", "バラの花束", "指揮棒", "メトロノーム",
                                 "あやつり人形", "手品師の帽子", "スモークマシン", "サンダーシート", "カスタネット",
                                 "オペラグラス", "蓄音機", "一輪車", "ファントムの仮面"],
                         gags: ["舞台を照らして、自分を見つけて、おじぎ。", "テイク1…アクション！友だちにカチン。",
                                "笑って、泣いて、また笑う。くすぐると効く。", "ジャグリング…ベチャッ。自分の頭に。",
                                "クンクン、ハックション、花びらだらけ。", "クレッシェンドで、楽団みんなが加わる。",
                                "カチ、コチ、カチ…すやすや。", "持ち主のまねをする。そのあと逆に。",
                                "トンとたたくと、ウサギがぴょん。たいていは。", "霧がもくもく。みんなどこへ行った？",
                                "ひと振りで雷！持ってる本人がびっくり。", "カチカチ、足ぶみ、オレ！ちゃんと返事する。",
                                "遠く、遠くを見て…ポインターを発見。", "ゼンマイを巻く。曲を聞くと、もっと大きく鳴らす。",
                                "ぐらぐら、ぐらぐら…セーフ！だいたいは。", "ないマントをひるがえして、消える。"])
        case .ko:
            return .init(items: ["스포트라이트", "슬레이트", "연극 가면", "토마토", "장미 꽃다발", "지휘봉", "메트로놈",
                                 "꼭두각시 인형", "마술사 모자", "포그 머신", "천둥 철판", "캐스터네츠", "오페라 글라스",
                                 "축음기", "외발자전거", "팬텀 가면"],
                         gags: ["무대를 비추다 자기를 찾고, 꾸벅 인사.", "테이크 1… 액션! 친구에게 딱!",
                                "웃고, 울고, 또 웃는다. 간지럼이 특효.", "저글링, 저글링… 철퍽. 자기 머리 위에.",
                                "킁킁, 에취, 사방에 꽃잎.", "크레셴도 한 번에 악단 전체가 따라온다.",
                                "똑, 딱, 똑… 쿨쿨.", "주인을 따라 한다. 그다음엔 반대로.",
                                "톡 치면 토끼가 폴짝. 대개는.", "안개가 자욱. 다들 어디 갔지?",
                                "한 번 흔들면 천둥! 들고 있던 쪽이 깜짝.", "딱딱, 발 구르기, 올레! 그리고 맞받아친다.",
                                "멀리, 아주 멀리 보다가… 포인터 발견.", "태엽을 감는다. 노래를 들으면 더 크게 튼다.",
                                "휘청, 휘청… 살았다! 거의.", "없는 망토를 휘날리고, 사라진다."])
        case .zhHans:
            return .init(items: ["聚光灯", "场记板", "戏剧面具", "番茄", "玫瑰花束", "指挥棒", "节拍器", "提线木偶",
                                 "魔术帽", "烟雾机", "雷声铁皮", "响板", "观剧望远镜", "留声机", "独轮车", "幽灵面具"],
                         gags: ["扫过舞台，找到自己，鞠个躬。", "第一条……开拍！给朋友来一声咔。",
                                "笑了哭，哭了笑。挠挠痒就好。", "抛啊抛……啪叽。砸在自己头上。",
                                "闻一闻，打个喷嚏，花瓣满天飞。", "一个渐强，整个乐队都跟上。",
                                "嘀，嗒，嘀……呼呼睡着。", "模仿主人，然后反过来。",
                                "轻轻一敲，蹦出一只兔子。通常是。", "雾气弥漫。大家都去哪儿了？",
                                "一抖就打雷！先吓到拿着它的自己。", "咔咔，跺脚，Olé！还会回应。",
                                "望向远方……找到了鼠标指针。", "上好发条。听到音乐就放得更响。",
                                "摇摇晃晃……稳住了！差不多。", "甩动一件不存在的斗篷，消失了。"])
        case .zhHK, .zhTW:
            return .init(items: ["聚光燈", "場記板", "戲劇面具", "番茄", "玫瑰花束", "指揮棒", "節拍器", "提線木偶",
                                 "魔術帽", "煙霧機", "雷聲鐵皮", "響板", "觀劇望遠鏡", "留聲機", "獨輪車", "幽靈面具"],
                         gags: ["掃過舞台，找到自己，鞠個躬。", "第一鏡……開拍！給朋友喀一聲。",
                                "笑了又哭，哭了又笑。搔搔癢就好。", "拋啊拋……啪嘰。砸在自己頭上。",
                                "聞一聞，打個噴嚏，花瓣滿天飛。", "一個漸強，整個樂團都跟上。",
                                "滴，答，滴……呼呼睡著。", "模仿主人，然後反過來。",
                                "輕輕一敲，蹦出一隻兔子。通常是。", "霧氣瀰漫。大家都跑去哪了？",
                                "一抖就打雷！先嚇到拿著它的自己。", "喀喀，跺腳，Olé！還會回應。",
                                "望向遠方……找到了滑鼠游標。", "上緊發條。聽到音樂就放得更大聲。",
                                "搖搖晃晃……穩住了！差不多。", "甩動一件不存在的斗篷，消失了。"])
        }
    }
}
