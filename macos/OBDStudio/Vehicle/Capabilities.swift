import Foundation

// Port of obdapp's src-tauri/src/vehicle/{capabilities,coding_catalog}.rs. The coding entries are candidates only —
// no payloads, offsets or access keys belong here, and no write capability is ever "available".

enum CapabilityKind: String, Sendable { case read, performance, coding, service }
enum CapabilityState: String, Sendable { case available, profileRequired, planned }
enum CapabilityRisk: String, Sendable { case readOnly, low, medium, high }

struct VehicleCapability: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var description: String
    var kind: CapabilityKind
    var state: CapabilityState
    var risk: CapabilityRisk
    var targetSection: String?
    var requirements: [String]
    var category: String?
}

enum Capabilities {
    static func all(for profile: DiagnosticProfile) -> [VehicleCapability] {
        var values: [VehicleCapability] = [
            read("dtc", "Chybové kódy všech jednotek", "Výpis potvrzených DTC včetně raw kódu, stavu a typu závady.", "overview"),
            read("temperatures", "Teploty kapalin a vzduchu", "Chladicí kapalina, motorový olej, sání a podporované výfukové senzory.", "engine"),
            read("pressures", "Tlaky motoru a přeplňování", "Tlak v sání, barometrický tlak, tlak paliva a profilové hodnoty turba.", "turbo"),
            read("air-fuel", "Průtok vzduchu a směs", "MAF, korekce směsi, poloha klapky a podporované lambda/NOx údaje.", "emissions"),
            read("electrical", "Elektrická síť", "Napětí palubní sítě a orientační vyhodnocení baterie a dobíjení.", "electrical"),
            read("emissions", "Emise a DPF/GPF", "Standardní emisní PID; výrobce-specifické MQB hodnoty vyžadují přesnou shodu ECU, software a skupiny signálů.", "dpf"),
            read("fuel", "Palivová data", "Hladina paliva, tlak v liště a okamžitý průtok, pokud je ECU poskytuje.", "fuel"),
            entry("transmission-temperature", "Teplota oleje převodovky", "Výrobce-specifická hodnota vyžaduje ověřený profil konkrétní převodovky.", .read, .profileRequired, .readOnly, ["Identita a software ECU převodovky", "Ověřený DID a dekodér"]),
            entry("brake-pressure", "Tlak brzdové soustavy", "Tlak a stavy ABS/ESC nejsou součástí legislativního OBD-II a musí je definovat profil ABS jednotky.", .read, .profileRequired, .readOnly, ["Identita ABS/ESC", "Ověřený DID a jednotka"]),
            entry("fuel-consumption", "Okamžitá a dlouhodobá spotřeba", "Přesný výpočet potřebuje stabilní záznam průtoku, rychlosti a variantní kalibraci.", .read, .planned, .readOnly, ["Podporovaný průtok paliva", "Časová řada", "Kalibrace paliva"]),
            entry("tank-volume", "Objem paliva v litrech", "Standardní OBD-II obvykle vrací procenta; litry vyžadují ověřený tvar nádrže a kalibraci modelu.", .read, .profileRequired, .readOnly, ["Varianta nádrže", "Kalibrační křivka", "Ověřený profil vozidla"]),
            entry("co2-estimate", "Výpočet emisí CO₂", "CO₂ se nebude vydávat za přímo měřenou hodnotu; výpočet musí uvést palivo, metodiku a nejistotu.", .read, .planned, .readOnly, ["Typ paliva", "Ověřený průtok", "Dokumentovaná metodika"]),
            entry("performance-tests", "Výkonové testy a grafy", "Záznam rychlosti, otáček a zatížení pro 0–100 km/h, 1/4 míle a grafy. Vyžaduje samostatný bezpečný záznamový režim.", .performance, .planned, .medium, ["Uzavřený prostor nebo závodní trať", "Obsluha aplikace spolujezdcem", "Stabilní vzorkovací frekvence"]),
        ]
        values.append(contentsOf: codingCapabilities())

        let services: [(String, String, String, CapabilityRisk)] = [
            ("clear-dtc", "Smazání závad", "Smazání až po opravě příčiny a následný kontrolní scan.", .low),
            ("service-reset", "Reset servisních intervalů", "Olejový a inspekční interval podle konkrétního profilu přístrojové desky.", .medium),
            ("parking-brake-service", "Servis elektronické parkovací brzdy", "Řízené otevření, zavření a základní nastavení po výměně destiček.", .high),
            ("battery-registration", "Registrace baterie", "Výrobce, kapacita, technologie AGM/EFB a sériové číslo.", .high),
            ("throttle-adaptation", "Adaptace klapek", "Základní nastavení pouze při splněných podmínkách ECU.", .high),
        ]
        for (id, title, description, risk) in services {
            let state: CapabilityState = id == "clear-dtc" && profile == .genericObd2 ? .available : .profileRequired
            values.append(
                entry(id, title, description, .service, state, risk, ["Vozidlo stojí", "Předepsaná diagnostická session", "Kontrola napětí a podmínek", "Možnost bezpečného návratu"]))
        }
        return values
    }

    private static func read(_ id: String, _ title: String, _ description: String, _ section: String) -> VehicleCapability {
        VehicleCapability(id: id, title: title, description: description, kind: .read, state: .available, risk: .readOnly, targetSection: section, requirements: [], category: nil)
    }

    private static func entry(
        _ id: String, _ title: String, _ description: String, _ kind: CapabilityKind, _ state: CapabilityState, _ risk: CapabilityRisk, _ requirements: [String]
    ) -> VehicleCapability {
        let section =
            switch kind {
            case .performance: "performance"
            case .coding: "coding"
            case .service: "service"
            case .read: "diagnostics"
            }
        return VehicleCapability(id: id, title: title, description: description, kind: kind, state: state, risk: risk, targetSection: section, requirements: requirements, category: nil)
    }

    // MARK: Coding candidates

    private typealias CodingEntry = (id: String, title: String, description: String, risk: CapabilityRisk, equipment: String)

    private static let codingGroups: [(String, [CodingEntry])] = [
        ("Přístroje a infotainment", [
            ("needle-sweep", "Needle Sweep / Staging", "Protočení ručiček při zapnutí zapalování, pokud ho přístrojový štít podporuje.", .medium, "Kompatibilní přístrojový štít a jeho firmware"),
            ("digital-speedometer", "Digitální rychloměr", "Číselné zobrazení rychlosti na displeji přístrojového štítu.", .medium, "Přístrojový štít s podporovaným displejem a položkou menu"),
            ("sport-displays", "Sportovní zobrazení", "Zobrazení výkonu a momentu; aktivace grafiky nezaručuje dostupnost skutečných dat.", .medium, "Podporovaný infotainment a datové signály motorové ECU"),
            ("startup-animation", "Startovací logo a animace", "Výběr existující uvítací grafiky podporované firmwarem; bez nahrávání cizího firmware.", .medium, "Konkrétní verze infotainmentu nebo přístrojového štítu"),
            ("infotainment-warnings", "Úvodní hlášky infotainmentu", "Kandidát pro nastavení úvodních upozornění; bezpečnostní hlášky nelze obecně vypínat.", .high, "Posouzení konkrétního upozornění a místních pravidel"),
            ("cluster-layout", "Grafika přístrojového štítu", "Pouze motivy explicitně kompatibilní s hardwarem, firmwarem a výbavou štítu.", .high, "Ověřená kompatibilita grafiky a indikátorů vozidla"),
            ("hidden-menus", "Rozšířené menu přístrojů", "Teplota oleje, stopky a další položky, pro které vůz skutečně poskytuje data.", .medium, "Přístrojový štít a potřebné zdrojové senzory"),
            ("video-in-motion", "Video in Motion", "Riziko rozptýlení řidiče; tato položka je pouze v katalogu a nemá dostupný zápis.", .high, "Samostatné bezpečnostní a právní posouzení; ne pro sledování řidičem za jízdy"),
        ]),
        ("Světla a viditelnost", [
            ("scandinavian-lights", "Skandinávské denní svícení", "Zadní světla společně s předním denním svícením.", .medium, "Centrální elektrika a odpovídající konfigurace zadních světel"),
            ("drl-signature", "Světelný podpis / Angel Eyes", "Nastavení existujících světelných prvků; název funkce nezaručuje podporu jiné značky.", .medium, "Příslušné světlomety, světelné moduly a schválený režim svícení"),
            ("corner-lights", "Přisvěcování do zatáček", "Nastavení podporované corner funkce a jejích spouštěcích podmínek.", .medium, "Kompatibilní mlhovky nebo světlomety, řídicí modul a vstup úhlu řízení"),
            ("drl-brightness", "Jas světel podle režimu", "Intenzita DRL a dalších podporovaných výstupů; bez univerzálních procent či rozsahů.", .high, "Přesný typ světelného výstupu, povolené meze a homologace"),
            ("coming-home", "Coming / Leaving Home", "Doba svícení, spouštěcí podmínky a podporované světelné výstupy.", .medium, "Centrální elektrika, konfigurace světel a případný světelný senzor"),
            ("ambient-colors", "Ambientní osvětlení", "Paleta barev a světelné zóny podle skutečně instalovaného hardware.", .medium, "RGB moduly, podporované zóny a kompatibilní infotainment"),
        ]),
        ("Komfort, okna a zamykání", [
            ("comfort-windows", "Komfortní ovládání oken", "Dálkové nebo dešťové zavírání, otevírání a podporované zpoždění.", .high, "Dveřní jednotky, ochrana proti přiskřípnutí a pro dešťový režim odpovídající senzor"),
            ("comfort-sunroof", "Komfortní ovládání střechy", "Zapojení střešního okna do podporovaného komfortního ovládání.", .high, "Střešní jednotka, ochrana proti přiskřípnutí a kompatibilní dálkové ovládání"),
            ("mirror-fold", "Sklápění zrcátek", "Načasování sklopení při zamknutí na voze s elektricky sklopnými zrcátky.", .medium, "Elektrické sklápění a podporované dveřní jednotky"),
            ("mirror-reverse-tilt", "Naklopení zrcátka při couvání", "Aktivace a případně úhel sklopení; přesná paměť polohy závisí na výbavě.", .medium, "Zrcátko s potřebnou polohovou zpětnou vazbou a kompatibilní paměťovou funkcí"),
            ("lock-confirmation", "Potvrzení zamknutí", "Zvukové potvrzení zamčení a odemčení podporovaným výstupem.", .medium, "Alarmová siréna nebo podporovaný klaksonový výstup; místní hluková pravidla"),
            ("seat-heating-memory", "Paměť vyhřívání", "Obnovení podporovaného nastavení sedadel či volantu po novém startu.", .medium, "Příslušné topné prvky a klimatizační, sedadlová nebo volantová jednotka"),
        ]),
        ("Jízdní režimy a upozornění", [
            ("start-stop", "Start-Stop a paměť tlačítka", "Pouze změny doložené pro konkrétní variantu. Univerzální změna napěťového prahu se nepoužívá.", .medium, "Ověřená varianta motorové ECU / energetického managementu a posouzení provozních pravidel"),
            ("comfort-indicators", "Komfortní blikání", "Počet bliknutí při krátkém dotyku páčky; povolené hodnoty určuje profil ECU.", .medium, "Centrální elektrika s podporovaným adaptačním kanálem"),
            ("drive-mode-memory", "Výchozí jízdní režim", "Paměť nebo výchozí režim po startu; nepřidává neinstalované jízdní funkce.", .medium, "Instalovaná volba režimů a kompatibilita všech dotčených jednotek"),
            ("seatbelt-warning", "Výstraha bezpečnostních pásů", "Bezpečnostní funkce. Změna akustického varování není v aplikaci zpřístupněna.", .high, "Samostatné bezpečnostní a právní posouzení; zapnutý pás zůstává nutný"),
        ]),
        ("Specifické varianty a elektrifikace", [
            ("rex-hold-charge", "REx · udržování nabití", "Kandidát pouze pro příslušné varianty s prodlužovačem dojezdu, například BMW i3 REx; ne obecná funkce elektromobilů.", .high, "Přesná varianta REx, trh, software a povolená strategie energetického managementu"),
            ("remote-preconditioning", "Předklimatizace z klíče", "Přiřazení podporované předklimatizace ovladači, pokud to konkrétní vozidlo umožňuje.", .high, "Podporovaná HVAC a přístupová jednotka; nesmí zrušit nouzovou funkci tlačítka"),
            ("chime-profile", "Profil akustických upozornění", "Pouze kompatibilní zvuky již přítomné ve firmware; bez kopírování dat jiné značky.", .medium, "Příslušný zvukový modul a zachování rozlišitelnosti bezpečnostních upozornění"),
        ]),
    ]

    static func codingCapabilities() -> [VehicleCapability] {
        codingGroups.flatMap { category, entries in
            entries.map { item in
                VehicleCapability(
                    id: item.id, title: item.title, description: item.description, kind: .coding, state: .profileRequired, risk: item.risk,
                    targetSection: "coding",
                    requirements: [
                        item.equipment, "Shoda značky, modelu, roku, výbavy, čísla dílu a software ECU", "Ověřený zápisový profil, záloha a kontrolní čtení",
                        "Stabilní napájení a podmínky podle servisního postupu",
                    ], category: category)
            }
        }
    }
}
