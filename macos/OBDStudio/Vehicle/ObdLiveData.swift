import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/vehicle/obd_live_data.rs: the legislated Mode 01 signal definitions per group.
// A PID whose byte layout is not publicly documented stays raw instead of being decoded by a guess.

enum ObdDecoder: Sendable {
    case byte, byteMinus40, bytePercent, fuelTrim, word, wordQuarter, wordHundredth, wordMilli, wordTimesTen, wordTwentieth
    case sensorArrayTemperature, rawOnly
}

struct ObdSignalDefinition: Sendable {
    var key: String
    var label: String
    var pid: UInt8
    var unit: String
    var precision: Int
    var decoder: ObdDecoder

    private func did() -> String { String(format: "01%02X", pid) }

    func decode(_ reply: StnReply) -> LiveDataValue {
        let expected = String(format: "41%02X", pid)
        let payload = reply.lines.compactMap(Self.compactHex).compactMap { line -> String? in
            guard let range = line.range(of: expected) else { return nil }
            return String(line[range.lowerBound...])
        }.first
        guard let payload else {
            return unavailable(.unsupported, detail: "Vozidlo nevrátilo očekávanou odpověď pro tento standardní PID.", raw: reply.raw)
        }
        let rawData = String(payload.dropFirst(expected.count))
        guard rawData.count % 2 == 0, let bytes = try? (rawData.isEmpty ? [] : Hex.parse(rawData)) else {
            return unavailable(.error, detail: "OBD-II odpověď obsahuje neplatná data.", raw: payload)
        }

        if case .rawOnly = decoder {
            return LiveDataValue(
                key: key, label: label, did: did(), value: nil, unit: unit, precision: precision, status: .available,
                assessment: Self.unknown(
                    "Syrová standardní data", "PID je podporovaný, ale veřejně ověřený dekodér není k dispozici. Raw data zůstávají viditelná pro audit."),
                rawResponse: payload, detail: bytes.map { String(format: "%02X", $0) }.joined(separator: " "))
        }

        func word() -> Double? { bytes.count >= 2 ? Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) : nil }
        let value: Double? =
            switch decoder {
            case .byte: bytes.first.map(Double.init)
            case .byteMinus40: bytes.first.map { Double($0) - 40 }
            case .bytePercent: bytes.first.map { Double($0) * 100 / 255 }
            case .fuelTrim: bytes.first.map { (Double($0) - 128) * 100 / 128 }
            case .word: word()
            case .wordQuarter: word().map { $0 / 4 }
            case .wordHundredth: word().map { $0 / 100 }
            case .wordMilli: word().map { $0 / 1000 }
            case .wordTimesTen: word().map { $0 * 10 }
            case .wordTwentieth: word().map { $0 / 20 }
            case .sensorArrayTemperature: Self.firstSensorTemperature(bytes)
            case .rawOnly: nil
            }

        guard let value else {
            return unavailable(.error, detail: "Odpověď je kratší, než vyžaduje standardní dekodér tohoto PID.", raw: payload)
        }
        return LiveDataValue(
            key: key, label: label, did: did(), value: value, unit: unit, precision: precision, status: .available,
            assessment: Assessments.signal(key: key, value: value), rawResponse: payload, detail: nil)
    }

    func unavailable(_ status: LiveDataStatus, detail: String, raw: String?) -> LiveDataValue {
        LiveDataValue(
            key: key, label: label, did: did(), value: nil, unit: unit, precision: precision, status: status,
            assessment: Self.unknown(status == .unsupported ? "PID není podporovaný" : "Nelze vyhodnotit", "Bez použitelné odpovědi nelze určit stav hodnoty."),
            rawResponse: raw, detail: detail)
    }

    private static func unknown(_ label: String, _ detail: String) -> LiveDataAssessment {
        LiveDataAssessment(level: .unknown, label: label, detail: detail)
    }

    private static func compactHex(_ line: String) -> String? {
        guard line.allSatisfy({ ($0.isASCII && $0.isHexDigit) || $0.isWhitespace }) else { return nil }
        let value = line.filter { $0.isASCII && $0.isHexDigit }.uppercased()
        return !value.isEmpty && value.count % 2 == 0 ? value : nil
    }

    private static func firstSensorTemperature(_ bytes: [UInt8]) -> Double? {
        guard let mask = bytes.first else { return nil }
        guard let index = (0..<4).first(where: { mask & (1 << $0) != 0 }) else { return nil }
        let offset = 1 + index * 2
        guard bytes.count >= offset + 2 else { return nil }
        return Double(UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])) / 10 - 40
    }
}

enum ObdSignals {
    private static func s(_ key: String, _ label: String, _ pid: UInt8, _ unit: String, _ precision: Int, _ decoder: ObdDecoder) -> ObdSignalDefinition {
        ObdSignalDefinition(key: key, label: label, pid: pid, unit: unit, precision: precision, decoder: decoder)
    }

    static let engine = [
        s("engineRpm", "Otáčky motoru", 0x0C, "rpm", 0, .wordQuarter),
        s("coolantTemperature", "Teplota chladicí kapaliny", 0x05, "°C", 0, .byteMinus40),
        s("oilTemperature", "Teplota motorového oleje", 0x5C, "°C", 0, .byteMinus40),
        s("intakeTemperature", "Teplota nasávaného vzduchu", 0x0F, "°C", 0, .byteMinus40),
        s("engineLoad", "Vypočtené zatížení motoru", 0x04, "%", 1, .bytePercent),
        s("vehicleSpeed", "Rychlost vozidla", 0x0D, "km/h", 0, .byte),
    ]
    static let injection = [
        s("fuelRailPressure", "Tlak paliva v liště", 0x23, "kPa", 0, .wordTimesTen),
        s("shortFuelTrim", "Krátkodobá korekce směsi", 0x06, "%", 1, .fuelTrim),
        s("longFuelTrim", "Dlouhodobá korekce směsi", 0x07, "%", 1, .fuelTrim),
        s("fuelRate", "Průtok paliva", 0x5E, "l/h", 2, .wordTwentieth),
    ]
    static let dpf = [
        s("exhaustTemperatureBank1", "Teplota výfuku · banka 1", 0x78, "°C", 1, .sensorArrayTemperature),
        s("exhaustTemperatureBank2", "Teplota výfuku · banka 2", 0x79, "°C", 1, .sensorArrayTemperature),
        s("dpfTemperature", "Teplota filtru pevných částic", 0x7C, "°C", 1, .sensorArrayTemperature),
        s("dpfPressureRaw", "Tlak DPF · syrová data", 0x7A, "", 0, .rawOnly),
    ]
    static let turbo = [
        s("intakeManifoldPressure", "Absolutní tlak v sání", 0x0B, "kPa", 0, .byte),
        s("ambientPressure", "Barometrický tlak", 0x33, "kPa", 0, .byte),
        s("massAirFlow", "Hmotnostní průtok vzduchu", 0x10, "g/s", 2, .wordHundredth),
        s("throttlePosition", "Poloha škrticí klapky", 0x11, "%", 1, .bytePercent),
    ]
    static let electrical = [s("batteryVoltage", "Napětí řídicí jednotky / palubní sítě", 0x42, "V", 3, .wordMilli)]
    static let emissions = [
        s("shortFuelTrim", "Krátkodobá korekce směsi", 0x06, "%", 1, .fuelTrim),
        s("longFuelTrim", "Dlouhodobá korekce směsi", 0x07, "%", 1, .fuelTrim),
        s("oxygenSensorsRaw", "Lambda sondy · konfigurace", 0x13, "", 0, .rawOnly),
        s("noxSensorRaw", "NOx senzor · syrová data", 0x83, "", 0, .rawOnly),
    ]
    static let fuel = [
        s("fuelLevel", "Hladina paliva", 0x2F, "%", 1, .bytePercent),
        s("fuelRailPressure", "Tlak paliva v liště", 0x23, "kPa", 0, .wordTimesTen),
        s("fuelRate", "Okamžitý průtok paliva", 0x5E, "l/h", 2, .wordTwentieth),
        s("distanceWithMil", "Vzdálenost s aktivní MIL", 0x21, "km", 0, .word),
    ]

    static func definitions(for group: LiveDataGroup) -> [ObdSignalDefinition] {
        switch group {
        case .engine: engine
        case .injectors: injection
        case .dpf: dpf
        case .turbo: turbo
        case .electrical: electrical
        case .emissions: emissions
        case .fuel: fuel
        }
    }

    /// The engine speed from a Mode 01 PID 0C reply — used to verify the engine is off before clearing DTCs.
    static func engineRpm(from reply: StnReply) -> Double? {
        engine.first { $0.pid == 0x0C }?.decode(reply).value
    }
}
