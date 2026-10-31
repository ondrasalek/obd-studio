import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/vehicle/control_units.rs: the ten read-only diagnostic areas of the MQB catalog, their
// control-unit addressing, DTC-list decoding and DID-probe validation.

enum ControlUnitArea: String, Codable, Sendable, CaseIterable, Identifiable {
    case transmission, chassis, interior, lighting, exterior, climate, infotainment, body, windows, drivingModes

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .transmission: "Převodovka a pohon"
        case .chassis: "Brzdy, podvozek a asistenti"
        case .interior: "Interiér a bezpečnost"
        case .lighting: "Světla"
        case .exterior: "Exteriér"
        case .climate: "Klimatizace"
        case .infotainment: "Infotainment"
        case .body: "Karoserie a komfort"
        case .windows: "Okna a dveře"
        case .drivingModes: "Jízdní režimy"
        }
    }
}

struct ControlUnitDefinition: Equatable, Sendable {
    var key: String
    var address: String
    var name: String
    var txId: UInt32
    var rxId: UInt32
}

struct DiagnosticTroubleCode: Equatable, Sendable {
    var code: String
    var raw: String
    var status: UInt8
    var failureType: UInt8
    var confirmed: Bool
    var active: Bool
}

enum ControlUnitScanStatus: String, Sendable { case detected, notDetected, error }

struct ControlUnitInfo: Equatable, Sendable, Identifiable {
    var key: String
    var address: String
    var name: String
    var txId: UInt32
    var rxId: UInt32
    var status: ControlUnitScanStatus
    var partNumber: String?
    var softwareVersion: String?
    var dtcCount: Int?
    var dtcs: [DiagnosticTroubleCode]
    var detail: String?

    var id: String { key + address }
}

struct ControlUnitAreaSnapshot: Equatable, Sendable {
    var area: ControlUnitArea
    var capturedAtMs: UInt64
    var units: [ControlUnitInfo]
}

enum DidProbeStatus: String, Sendable { case readable, unsupported, rejected, error }

struct DidProbeValue: Equatable, Sendable, Identifiable {
    var did: String
    var status: DidProbeStatus
    var dataHex: String?
    var payloadHex: String?
    var rawResponse: String?
    var detail: String

    var id: String { did }
}

struct DidProbeSnapshot: Equatable, Sendable {
    var area: ControlUnitArea
    var unitKey: String
    var unitName: String
    var address: String
    var txId: UInt32
    var rxId: UInt32
    var capturedAtMs: UInt64
    var values: [DidProbeValue]
}

enum ControlUnits {
    /// Confirmed-DTC list. Sub-function 0x02 is more reliable on MQB than 0x01 (a bare count), which some units reject.
    static let confirmedDtcListRequest = "190208"
    static let maxDidProbes = 16

    private static func u(_ key: String, _ address: String, _ name: String, _ tx: UInt32, _ rx: UInt32) -> ControlUnitDefinition {
        ControlUnitDefinition(key: key, address: address, name: name, txId: tx, rxId: rx)
    }

    private static let centralElectrics = u("centralElectrics", "09", "Centrální elektrika J519", 0x70E, 0x778)
    private static let deckLid = u("deckLid", "6D", "Elektrické víko zavazadlového prostoru", 0x723, 0x78D)
    private static let transmissionEcu = u("transmission", "02", "Řídicí jednotka převodovky", 0x7E1, 0x7E9)
    private static let gateway = u("gateway", "19", "Diagnostická brána J533", 0x710, 0x77A)
    private static let steeringAssist = u("steeringAssist", "44", "Posilovač řízení", 0x712, 0x77C)
    private static let adaptiveDamping = u("adaptiveDamping", "14", "Adaptivní podvozek DCC", 0x772, 0x7DC)
    private static let informationElectronics = u("informationElectronics", "5F", "Informační elektronika", 0x773, 0x7DD)
    private static let allWheelDrive = u("allWheelDrive", "22", "Pohon všech kol", 0x71D, 0x787)

    static func definitions(for area: ControlUnitArea) -> [ControlUnitDefinition] {
        switch area {
        case .transmission:
            [transmissionEcu, allWheelDrive, u("gearSelector", "81", "Volicí páka převodovky", 0x753, 0x7BD)]
        case .chassis:
            [
                u("absEsc", "03", "ABS / ESC", 0x713, 0x77D),
                u("parkingBrake", "53", "Elektronická parkovací brzda", 0x752, 0x7BC),
                steeringAssist, adaptiveDamping,
                u("adaptiveCruise", "13", "Adaptivní tempomat", 0x757, 0x7C1),
                u("frontCamera", "A5", "Kamera asistenčních systémů", 0x74F, 0x7B9),
            ]
        case .interior:
            [
                u("dashboard", "17", "Přístrojový panel", 0x714, 0x77E),
                u("airbag", "15", "Airbag", 0x715, 0x77F),
                u("steeringColumn", "16", "Elektronika sloupku řízení", 0x70C, 0x776),
                u("driverSeat", "36", "Sedadlo řidiče", 0x74C, 0x7B6),
                u("passengerSeat", "06", "Sedadlo spolujezdce", 0x74D, 0x7B7),
            ]
        case .lighting:
            [
                centralElectrics,
                u("headlightRange", "55", "Regulace sklonu světlometů", 0x754, 0x7BE),
                u("highBeamAssist", "20", "Asistent dálkových světel", 0x748, 0x7B2),
            ]
        case .exterior:
            [
                u("parkingAssist", "10", "Parkovací asistence", 0x70A, 0x774),
                u("rearCamera", "6C", "Zadní kamera", 0x769, 0x7D3),
                deckLid,
                u("trailer", "69", "Tažné zařízení", 0x747, 0x7B1),
                u("laneChangeAssist", "3C", "Asistent změny jízdního pruhu", 0x74E, 0x7B8),
            ]
        case .climate:
            [
                u("climatronic", "08", "Climatronic J255", 0x746, 0x7B0),
                u("auxiliaryHeater", "18", "Přídavné topení", 0x76A, 0x7D4),
                u("rearClimate", "28", "Zadní ovládání klimatizace", 0x71A, 0x784),
                u("airConditioningCompressor", "C5", "Kompresor klimatizace", 0x719, 0x783),
            ]
        case .infotainment:
            [
                informationElectronics,
                u("radio", "56", "Rádio", 0x718, 0x782),
                u("navigation", "37", "Navigace", 0x76C, 0x7D6),
                u("soundSystem", "47", "Zvukový systém", 0x76F, 0x7D9),
                u("telematics", "75", "Telematika", 0x767, 0x7D1),
                u("telephone", "77", "Telefonní rozhraní", 0x76B, 0x7D5),
            ]
        case .body:
            [
                centralElectrics,
                u("comfort", "46", "Centrální komfortní systém", 0x70D, 0x777),
                u("accessStart", "05", "Přístup a start KESSY", 0x732, 0x79C),
                gateway, deckLid,
                u("roof", "CA", "Střešní systém", 0x72D, 0x797),
            ]
        case .windows:
            [
                u("driverDoor", "42", "Dveře a okno řidiče", 0x74A, 0x7B4),
                u("passengerDoor", "52", "Dveře a okno spolujezdce", 0x74B, 0x7B5),
                u("rearLeftDoor", "BB", "Levé zadní dveře a okno", 0x73E, 0x7A8),
                u("rearRightDoor", "BC", "Pravé zadní dveře a okno", 0x73F, 0x7A9),
            ]
        case .drivingModes:
            [
                u("engine", "01", "Řídicí jednotka motoru", 0x7E0, 0x7E8),
                transmissionEcu, gateway, steeringAssist, adaptiveDamping, informationElectronics, allWheelDrive,
            ]
        }
    }

    static func findDefinition(area: ControlUnitArea, unitKey: String) throws -> ControlUnitDefinition {
        guard let definition = definitions(for: area).first(where: { $0.key == unitKey }) else {
            throw AppError.validation("Řídicí jednotka nepatří do vybrané oblasti diagnostického katalogu.")
        }
        return definition
    }

    /// De-duplicates the DIDs (keeping order) and enforces the 1…16 bound of one probe.
    static func validateProbeDids(_ dids: [UInt16]) throws -> [UInt16] {
        if dids.isEmpty { throw AppError.validation("Zadejte alespoň jeden čtyřmístný DID.") }
        if dids.count > maxDidProbes { throw AppError.validation("Jeden průzkum může obsahovat nejvýše \(maxDidProbes) DID.") }
        var known = Set<UInt16>()
        return dids.filter { known.insert($0).inserted }
    }

    static func extractDidData(_ payloadHex: String, did: UInt16) -> String? {
        let prefix = String(format: "62%04X", did)
        guard payloadHex.hasPrefix(prefix) else { return nil }
        let data = String(payloadHex.dropFirst(prefix.count))
        return data.count % 2 == 0 && data.allSatisfy({ $0.isASCII && $0.isHexDigit }) ? data : nil
    }

    static func decodeAsciiIdentifier(_ payloadHex: String, did: UInt16) -> String? {
        guard let data = extractDidData(payloadHex, did: did), let bytes = try? (data.isEmpty ? [] : Hex.parse(data)) else { return nil }
        func padding(_ byte: UInt8) -> Bool { byte == 0x00 || byte == 0xFF || [0x20, 0x09, 0x0A, 0x0C, 0x0D].contains(byte) }
        guard let first = bytes.firstIndex(where: { !padding($0) }), let last = bytes.lastIndex(where: { !padding($0) }) else { return nil }
        let value = String(decoding: bytes[first...last], as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    /// `59 02 <availabilityMask> { <3 B DTC><1 B status> }*`; a bare mask is a valid, empty list.
    static func decodeDtcList(_ payloadHex: String) -> [DiagnosticTroubleCode]? {
        guard payloadHex.hasPrefix("5902") else { return nil }
        let data = String(payloadHex.dropFirst(4))
        guard data.count >= 2, (data.count - 2) % 8 == 0, data.allSatisfy({ $0.isASCII && $0.isHexDigit }),
            let all = try? Hex.parse(data)
        else { return nil }
        let systems: [Character] = ["P", "C", "B", "U"]
        let entries = Array(all.dropFirst())
        return stride(from: 0, to: entries.count, by: 4).map { start in
            let entry = Array(entries[start..<start + 4])
            let code = String(systems[Int(entry[0] >> 6)]) + String((entry[0] >> 4) & 0x03) + String(format: "%X%02X", entry[0] & 0x0F, entry[1])
            return DiagnosticTroubleCode(
                code: code, raw: String(format: "%02X %02X %02X", entry[0], entry[1], entry[2]), status: entry[3], failureType: entry[2],
                confirmed: entry[3] & 0x08 != 0, active: entry[3] & 0x01 != 0)
        }
    }
}
