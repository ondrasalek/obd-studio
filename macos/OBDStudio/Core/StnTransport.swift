import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/transport/stn.rs: a half-duplex command transport for the STN client. Both the real
// serial port and the offline demo go through the same STN parser and higher protocol layers; implementations return
// the raw adapter reply including the terminating `>` prompt.

protocol StnTransport: AnyObject {
    func clearInput() throws
    func exchange(_ command: String, timeout: TimeInterval) throws -> String
    var transportDescription: String { get }
    var isSimulated: Bool { get }
}

extension StnTransport {
    var isSimulated: Bool { false }
}

/// The real adapter on a `/dev/cu.*` serial port (115200 8-N-1), through OBDKit's POSIX serial transport.
final class SerialStnTransport: StnTransport {
    private let port: SerialTransport
    private let path: String

    init(path: String) throws {
        if path.hasPrefix("/dev/tty.") {
            throw AppError.serial("Port \(path) je dial-in zařízení; na macOS použijte odpovídající /dev/cu.* port.")
        }
        do { port = try SerialTransport(portName: path, baudRate: 115_200) } catch let error as AdapterError {
            throw AppError.serial("Port \(path) nelze otevřít: \(error.localizedDescription)")
        }
        self.path = path
    }

    func clearInput() throws {
        do { try port.flushInput() } catch let error as AdapterError {
            throw AppError.serial("Vyčištění vstupu portu selhalo: \(error.localizedDescription)")
        }
    }

    func exchange(_ command: String, timeout: TimeInterval) throws -> String {
        do {
            try port.writeLine(command)
            return try port.readUntilPrompt(timeout: timeout) + ">"
        } catch let error as AdapterError {
            switch error {
            case .timeout(let ms): throw AppError.serial("Timeout po \(ms) ms při čekání na prompt adaptéru.")
            case .write(let message): throw AppError.serial("Zápis na port selhal: \(message)")
            case .read(let message): throw AppError.serial("Čtení z portu selhalo: \(message)")
            case .responseTooLong: throw AppError.serial("Odpověď adaptéru překročila bezpečný limit 64 KiB.")
            default: throw AppError.serial(error.localizedDescription)
            }
        }
    }

    var transportDescription: String { "USB sériový port \(path)" }
}

/// A deterministic offline STN adapter for UI development and parser tests. It generates raw adapter replies; no
/// decoded diagnostic model bypasses the production parsing path.
final class DemoStnTransport: StnTransport {
    private let profile: DiagnosticProfile
    private var responseId: UInt32 = 0x7E8

    init(profile: DiagnosticProfile) { self.profile = profile }

    func clearInput() throws {}

    func exchange(_ command: String, timeout: TimeInterval) throws -> String { response(command) }

    var transportDescription: String { "offline demo · \(profile.displayName)" }
    var isSimulated: Bool { true }

    private func response(_ command: String) -> String {
        let upper = command.trimmingCharacters(in: .whitespaces).uppercased()
        if upper.hasPrefix("ATCRA ") {
            if let id = UInt32(upper.dropFirst(6).trimmingCharacters(in: .whitespaces), radix: 16) { responseId = id }
            return Self.ok
        }

        switch upper {
        case "ATZ": return "OBDLink EX demo\r>"
        case "STDI": return "OBDLink EX · offline demo\r>"
        case "STI": return "STN2232 v5.13.1 DEMO\r>"
        case "STVR": return "12.70V\r>"
        case "STPBRR": return "500000\r>"
        case "STPRS": return "ISO 15765-4 CAN 11/500\r>"
        case "0100": return "4100BE3EA813\r>"
        case "0902": return "014\r0: 49 02 01 54 4D 42\r1: 44 45 4D 4F 30 30 30\r2: 30 30 30 30 30 30 31\r>"
        case "03": return "4301330000\r>"
        case "04": return "44\r>"
        default: break
        }
        if upper == "010C", profile == .genericObd2 { return "410C0000\r>" }
        if upper.hasPrefix("01"), upper.count == 4 { return Self.standardPidResponse(String(upper.dropFirst(2))) }
        if upper.hasPrefix("STPX ") { return stpxResponse(upper) }
        return Self.ok
    }

    private func stpxResponse(_ command: String) -> String {
        guard let payload = command.split(separator: ",").lazy.compactMap({ part -> String? in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("D:") ? String(trimmed.dropFirst(2)) : nil
        }).first else { return "?\r>" }

        let response: String
        if payload == "22F187" {
            response = "62F187" + Self.asciiHex("DEMO-" + String(format: "%03X", responseId))
        } else if payload == "22F189" {
            response = "62F189" + Self.asciiHex("1.0-DEMO")
        } else if payload == "190208" {
            response = [0x77D, 0x778].contains(responseId) ? "5902FF11223308" : "5902FF"
        } else if payload.hasPrefix("22") {
            let did = String(payload.dropFirst(2))
            if let data = Self.demoDidData(did) { response = "62" + did + data } else { response = "7F2231" }
        } else if payload.hasPrefix("01"), payload.count == 4 {
            return String(format: "%03X", responseId) + Self.standardPidResponse(String(payload.dropFirst(2))).drop { $0.isWhitespace }
        } else if payload == "3E00" {
            response = "7E00"
        } else {
            response = "7F1111"
        }
        return String(format: "%03X", responseId) + response + "\r>"
    }

    private static let ok = "OK\r>"

    private static func standardPidResponse(_ pid: String) -> String {
        let data: String
        switch pid {
        case "04": data = "4D"
        case "05", "5C": data = "82"
        case "06": data = "82"
        case "07": data = "7D"
        case "0B", "33": data = "64"
        case "0C": data = "0C80"
        case "0D": data = "00"
        case "0F": data = "3C"
        case "10": data = "04E2"
        case "11": data = "26"
        case "13": data = "01"
        case "21": data = "0000"
        case "23": data = "09C4"
        case "2F": data = "A6"
        case "42": data = "3138"
        case "5E": data = "0018"
        case "78", "79", "7C": data = "01170C"
        case "7A": data = "001E"
        case "83": data = "010064"
        default: return "NO DATA\r>"
        }
        return "41\(pid)\(data)\r>"
    }

    private static func demoDidData(_ did: String) -> String? {
        switch did {
        case "F40C": "0C80"
        case "F405": "82"
        case "11BE": "0E2F"
        case "F40F": "3C"
        case "F410": "04E2"
        case "105E": "0276"
        case "1047": "012C"
        case "10FF": "000A"
        case "1105": "FFF8"
        case "1100": "0005"
        case "1104": "FFFC"
        case "2609": "04E2"
        case "1ABE": "0384"
        case "1ABD": "14000000"
        case "14F5": "0006"
        case "11B2": "240F"
        case "10F9": "2260"
        case "1ABA": "0708"
        case "1AC9": "00"
        case "1B0E": "3200"
        case "1149": "03E8"
        case "1057": "03E8"
        case "10FB": "2260"
        case "F433": "64"
        default: nil
        }
    }

    private static func asciiHex(_ value: String) -> String { value.utf8.map { String(format: "%02X", $0) }.joined() }
}
