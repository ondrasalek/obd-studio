import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/vehicle/live_data.rs: live-data groups, the manufacturer (UDS DID) signal
// definitions, their decoding and the orientation-only assessment of values.

enum LiveDataGroup: String, Codable, Sendable, CaseIterable, Identifiable {
    case engine, injectors, dpf, turbo, electrical, emissions, fuel

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .engine: "Motor"
        case .injectors: "Vstřikování"
        case .dpf: "Filtr pevných částic"
        case .turbo: "Přeplňování"
        case .electrical: "Elektrická síť"
        case .emissions: "Emise a směs"
        case .fuel: "Palivová soustava"
        }
    }
}

enum LiveDataStatus: String, Codable, Sendable { case available, unverified, unsupported, error }

enum LiveDataAssessmentLevel: String, Codable, Sendable { case normal, information, attention, critical, unknown }

struct LiveDataAssessment: Equatable, Sendable {
    var level: LiveDataAssessmentLevel
    var label: String
    var detail: String
}

struct LiveDataValue: Equatable, Sendable, Identifiable {
    var key: String
    var label: String
    var did: String
    var value: Double?
    var unit: String
    var precision: Int
    var status: LiveDataStatus
    var assessment: LiveDataAssessment
    var rawResponse: String?
    var detail: String?

    var id: String { key + did }
}

struct LiveDataSnapshot: Equatable, Sendable {
    var group: LiveDataGroup
    var ecuName: String
    var txId: UInt32
    var rxId: UInt32
    var capturedAtMs: UInt64
    var verification: LiveDataVerification
    var values: [LiveDataValue]
}

let engineTxId: UInt32 = 0x7E0
let engineRxId: UInt32 = 0x7E8

// MARK: Signal definitions

struct SignalDefinition: Sendable {
    var key: String
    var label: String
    var did: UInt16
    var unit: String
    var precision: Int
    var decoder: DidDecoder

    /// Decodes a positive `62 <did> <data>` payload into a value.
    func available(payloadHex: String) throws -> LiveDataValue {
        let expectedPrefix = String(format: "62%04X", did)
        guard payloadHex.hasPrefix(expectedPrefix) else {
            throw AppError.adapter(String(format: "DID 0x%04X vrátil neočekávaný payload %@.", did, payloadHex))
        }
        guard let bytes = try? Hex.parse(String(payloadHex.dropFirst(expectedPrefix.count))), !payloadHex.dropFirst(expectedPrefix.count).isEmpty else {
            throw AppError.adapter("Živá data obsahují neplatný hex payload.")
        }
        guard let value = decoder.decode(bytes) else {
            throw AppError.adapter(String(format: "DID 0x%04X nevrátil očekávaných %d B dat.", did, decoder.width))
        }
        return LiveDataValue(
            key: key, label: label, did: String(format: "%04X", did), value: value, unit: unit, precision: precision, status: .available,
            assessment: Assessments.signal(key: key, value: value), rawResponse: payloadHex, detail: nil)
    }

    func unavailable(_ status: LiveDataStatus, detail: String, rawResponse: String? = nil) -> LiveDataValue {
        let label: String =
            switch status {
            case .unsupported: "Nepodporováno"
            case .error: "Nelze vyhodnotit"
            case .available: "Bez hodnocení"
            case .unverified: "Neověřená varianta ECU"
            }
        return LiveDataValue(
            key: key, label: self.label, did: String(format: "%04X", did), value: nil, unit: unit, precision: precision, status: status,
            assessment: LiveDataAssessment(level: .unknown, label: label, detail: detail), rawResponse: rawResponse, detail: detail)
    }
}

enum Signals {
    private static func s(_ key: String, _ label: String, _ did: UInt16, _ unit: String, _ precision: Int, _ decoder: DidDecoder) -> SignalDefinition {
        SignalDefinition(key: key, label: label, did: did, unit: unit, precision: precision, decoder: decoder)
    }

    private static let kelvinTenths = DidDecoder.u16(scale: 0.1, offset: -273.1)
    private static let signedHundredths = DidDecoder.i16(scale: 0.01, offset: 0)

    static let engine: [SignalDefinition] = [
        s("engineRpm", "Otáčky motoru", 0xF40C, "rpm", 0, .u16(scale: 0.25, offset: 0)),
        s("coolantTemperature", "Chladicí kapalina", 0xF405, "°C", 0, .u8(scale: 1, offset: -40)),
        s("oilTemperature", "Teplota motorového oleje", 0x11BE, "°C", 1, kelvinTenths),
        s("intakeTemperature", "Teplota nasávaného vzduchu", 0xF40F, "°C", 0, .u8(scale: 1, offset: -40)),
        s("massAirFlow", "Hmotnostní průtok vzduchu", 0xF410, "g/s", 2, .u16(scale: 0.01, offset: 0)),
        s("controlModuleVoltage", "Napětí řídicí jednotky", 0x105E, "V", 2, .u16(scale: 0.02, offset: 0)),
        s("engineTorque", "Aktuální točivý moment", 0x1047, "Nm", 1, .u16(scale: 0.1, offset: 0)),
    ]

    static let injectors: [SignalDefinition] = [
        s("injectorDeviation1", "Korekce vstřiku · válec 1", 0x10FF, "mg/zdvih", 2, signedHundredths),
        s("injectorDeviation2", "Korekce vstřiku · válec 2", 0x1105, "mg/zdvih", 2, signedHundredths),
        s("injectorDeviation3", "Korekce vstřiku · válec 3", 0x1100, "mg/zdvih", 2, signedHundredths),
        s("injectorDeviation4", "Korekce vstřiku · válec 4", 0x1104, "mg/zdvih", 2, signedHundredths),
    ]

    static let dpf: [SignalDefinition] = [
        s("dpfSootCalculated", "Vypočtená hmotnost sazí", 0x2609, "g", 2, signedHundredths),
        s("dpfSootMeasured", "Měřená hmotnost sazí", 0x1ABE, "g", 2, signedHundredths),
        s("dpfAshMass", "Hmotnost popela", 0x1ABD, "g", 2, .u32(scale: 0.000_000_119_21, offset: 0)),
        s("dpfDifferentialPressure", "Diferenční tlak", 0x14F5, "hPa", 0, .u16(scale: 1, offset: 0)),
        s("dpfInletTemperature", "Teplota před filtrem", 0x11B2, "°C", 1, kelvinTenths),
        s("dpfOutletTemperature", "Teplota za filtrem", 0x10F9, "°C", 1, kelvinTenths),
        s("distanceSinceRegeneration", "Vzdálenost od regenerace", 0x1ABA, "km", 1, .u16(scale: 0.1, offset: 0)),
        s("interruptedRegenerations", "Přerušené regenerace", 0x1AC9, "×", 0, .u8(scale: 1, offset: 0)),
    ]

    static let turbo: [SignalDefinition] = [
        s("boostPressureActual", "Skutečný plnicí tlak", 0x1B0E, "hPa", 0, .u16(scale: 0.078_125, offset: 0)),
        s("boostPressureSpecified", "Požadovaný plnicí tlak", 0x1149, "hPa", 0, .u16(scale: 1, offset: 0)),
        s("boostPressure", "Plnicí tlak", 0x1057, "bar", 2, .u16(scale: 0.001, offset: 0)),
        s("turboTemperature", "Teplota za turbodmychadlem", 0x10FB, "°C", 1, kelvinTenths),
        s("ambientPressure", "Atmosférický tlak", 0xF433, "kPa", 0, .u8(scale: 1, offset: 0)),
    ]

    static func definitions(for group: LiveDataGroup) -> [SignalDefinition] {
        switch group {
        case .engine: engine
        case .injectors: injectors
        case .dpf: dpf
        case .turbo: turbo
        case .electrical, .emissions, .fuel: []
        }
    }
}

// MARK: Assessment

/// Orientation-only judgements. They are not service limits of the manufacturer, and a "normal" result means only an
/// orientative range, not a confirmation that the component is sound.
enum Assessments {
    static func make(_ level: LiveDataAssessmentLevel, _ label: String, _ detail: String) -> LiveDataAssessment {
        LiveDataAssessment(level: level, label: label, detail: detail)
    }
    static func normal(_ detail: String) -> LiveDataAssessment { make(.normal, "V orientačním rozsahu", detail) }
    static func contextual(_ label: String, _ detail: String) -> LiveDataAssessment { make(.information, label, detail) }
    static func attention(_ label: String, _ detail: String) -> LiveDataAssessment { make(.attention, label, detail) }
    static func critical(_ label: String, _ detail: String) -> LiveDataAssessment { make(.critical, label, detail) }

    static func signal(key: String, value: Double) -> LiveDataAssessment {
        switch key {
        case "engineRpm": return engineRpm(value)
        case "coolantTemperature": return coolantTemperature(value)
        case "oilTemperature": return oilTemperature(value)
        case "intakeTemperature": return intakeTemperature(value)
        case "controlModuleVoltage": return controlModuleVoltage(value)
        case "injectorDeviation1", "injectorDeviation2", "injectorDeviation3", "injectorDeviation4": return injectorDeviation(value)
        case "dpfSootCalculated": return dpfSoot(value, measured: false)
        case "dpfSootMeasured": return dpfSoot(value, measured: true)
        case "dpfDifferentialPressure": return dpfPressure(value)
        case "dpfInletTemperature", "dpfOutletTemperature", "turboTemperature": return exhaustTemperature(value)
        case "distanceSinceRegeneration": return regenerationDistance(value)
        case "interruptedRegenerations": return interruptedRegenerations(value)
        case "ambientPressure": return ambientPressure(value)
        case "dpfAshMass":
            return make(.information, "Sledujte trend", "Limit popela závisí na konkrétní variantě DPF a nelze jej bezpečně určit pouze z této hodnoty.")
        case "massAirFlow", "engineTorque":
            return contextual("Vyžaduje provozní kontext", "Hodnota se mění podle zatížení a otáček; samostatně neurčuje technický stav motoru.")
        case "boostPressureActual", "boostPressureSpecified", "boostPressure":
            return contextual("Vyžaduje porovnání", "Plnicí tlak je potřeba hodnotit při zatížení společně s požadovanou hodnotou.")
        case "batteryVoltage", "alternatorVoltage": return controlModuleVoltage(value)
        case "fuelLevel":
            return value < 10
                ? attention("Nízká hladina paliva", "Doplňte palivo; jízda s velmi nízkou hladinou může omezit některé diagnostické testy.")
                : normal("Hladina paliva je dostatečná")
        case "shortFuelTrim", "longFuelTrim":
            let deviation = abs(value)
            if deviation <= 10 { return normal("Korekce směsi je v obvyklém rozsahu") }
            if deviation <= 20 { return attention("Zvýšená korekce směsi", "Ověřte netěsnosti sání, tlak paliva a stav lambda regulace.") }
            return critical("Výrazná korekce směsi", "Hodnota vyžaduje diagnostiku palivové a sací soustavy.")
        case "vehicleSpeed", "engineLoad", "throttlePosition", "fuelRate", "fuelRailPressure", "lambdaEquivalence":
            return contextual("Vyžaduje provozní kontext", "Hodnota závisí na jízdním režimu, zatížení a typu motoru.")
        default:
            return contextual("Informativní hodnota", "Pro tuto hodnotu zatím není v aktivním profilu definován bezpečný limit.")
        }
    }

    static func engineRpm(_ v: Double) -> LiveDataAssessment {
        if v < 300 { return contextual("Motor stojí", "Hodnota odpovídá zapnutému zapalování bez běžícího motoru.") }
        if v < 550 { return contextual("Startovací otáčky", "Nízká hodnota může krátce odpovídat startování motoru.") }
        if v <= 1_100 { return make(.normal, "Volnoběžný rozsah", "Otáčky jsou v obvyklém rozsahu volnoběhu.") }
        if v <= 4_500 { return contextual("Provozní otáčky", "Vyšší otáčky jsou běžné při jízdě; stav závisí na zatížení a teplotě motoru.") }
        return make(.attention, "Vysoké otáčky", "Hodnota je vysoká; posuďte ji podle typu motoru a aktuální jízdní situace.")
    }

    static func coolantTemperature(_ v: Double) -> LiveDataAssessment {
        if v < 70 { return contextual("Motor se zahřívá", "Teplota je pod běžným rozsahem zahřátého motoru.") }
        if v <= 105 { return normal("Běžná provozní teplota") }
        if v <= 115 { return attention("Zvýšená teplota", "Sledujte, zda teplota dále neroste.") }
        return critical("Přehřátí motoru", "Bezpečně zastavte a řiďte se pokyny výrobce vozidla.")
    }

    static func oilTemperature(_ v: Double) -> LiveDataAssessment {
        if v < 70 { return contextual("Olej se zahřívá", "Před vysokým zatížením nechte motorový olej dosáhnout provozní teploty.") }
        if v <= 120 { return normal("Běžná provozní teplota") }
        if v <= 135 { return attention("Zvýšená teplota oleje", "Omezte zatížení a sledujte další vývoj teploty.") }
        return critical("Velmi vysoká teplota oleje", "Omezte zatížení a postupujte podle pokynů výrobce vozidla.")
    }

    static func intakeTemperature(_ v: Double) -> LiveDataAssessment {
        if v <= 70 { return normal("Přijatelná teplota sání") }
        if v <= 90 { return attention("Teplý nasávaný vzduch", "Hodnotu ovlivňuje okolní teplota, stání vozidla a zatížení motoru.") }
        return attention("Velmi teplý nasávaný vzduch", "Zkontrolujte hodnotu za jízdy a funkci chlazení plnicího vzduchu.")
    }

    static func controlModuleVoltage(_ v: Double) -> LiveDataAssessment {
        if v < 11.5 { return critical("Velmi nízké napětí", "Diagnostické nebo servisní procedury neprovádějte; zkontrolujte baterii a napájení.") }
        if v < 12.0 { return attention("Nízké napětí", "Zkontrolujte stav baterie, zejména před delší diagnostikou.") }
        if v <= 15.2 { return normal("Napětí je v obvyklém rozsahu") }
        if v <= 15.8 { return attention("Zvýšené napětí", "Ověřte nabíjecí soustavu a podmínky měření.") }
        return critical("Velmi vysoké napětí", "Ukončete diagnostické procedury a nechte zkontrolovat nabíjecí soustavu.")
    }

    static func injectorDeviation(_ v: Double) -> LiveDataAssessment {
        let deviation = abs(v)
        if deviation <= 1.5 { return normal("Korekce je vyrovnaná") }
        if deviation <= 3.0 { return attention("Zvýšená korekce", "Porovnejte všechny válce na zahřátém motoru při stabilním volnoběhu.") }
        return critical("Výrazná korekce", "Hodnota vyžaduje odborné ověření vstřikování a mechanického stavu válce.")
    }

    static func dpfSoot(_ v: Double, measured: Bool) -> LiveDataAssessment {
        if measured, v < 0 { return contextual("Korekce modelu", "Mírně záporná měřená hodnota může vzniknout korekcí modelu diferenčního tlaku.") }
        if v < 20 { return normal("Nízké až běžné zanesení") }
        if v <= 40 { return attention("Zvýšené množství sazí", "Může se blížit nebo probíhat regenerace; sledujte teploty a další vývoj.") }
        return critical("Vysoké množství sazí", "Další postup ověřte servisní diagnostikou; nevynucujte regeneraci bez kontrolních podmínek.")
    }

    static func dpfPressure(_ v: Double) -> LiveDataAssessment {
        if v <= 15 { return normal("Nízký diferenční tlak") }
        if v <= 40 { return attention("Zvýšený diferenční tlak", "Výsledek porovnejte na zahřátém motoru při volnoběhu; při zatížení je vyšší tlak běžný.") }
        return attention("Vysoký diferenční tlak", "Hodnota bez znalosti otáček není definitivní; ověřte ji při stabilním volnoběhu.")
    }

    static func exhaustTemperature(_ v: Double) -> LiveDataAssessment {
        v <= 750
            ? normal("Teplota v měřitelném provozním rozsahu")
            : attention("Velmi vysoká teplota", "Vysoká teplota může souviset s regenerací DPF; sledujte provozní stav vozidla.")
    }

    static func regenerationDistance(_ v: Double) -> LiveDataAssessment {
        v <= 600
            ? normal("Běžný interval od regenerace")
            : attention("Dlouhý interval od regenerace", "Posuďte společně s množstvím sazí, teplotami a jízdním profilem.")
    }

    static func interruptedRegenerations(_ v: Double) -> LiveDataAssessment {
        v < 0.5
            ? normal("Bez přerušené regenerace")
            : attention("Regenerace byla přerušena", "Opakované přerušování může zvyšovat zanesení; sledujte četnost a množství sazí.")
    }

    static func ambientPressure(_ v: Double) -> LiveDataAssessment {
        (70.0...110.0).contains(v)
            ? normal("Plausibilní atmosférický tlak")
            : contextual("Ověřte podle nadmořské výšky", "Atmosférický tlak výrazně závisí na počasí a nadmořské výšce.")
    }
}
