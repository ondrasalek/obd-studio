import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/{error,events}.rs, adapter/stn/parser.rs and protocol/{uds,obd2}.
//
// Unlike OpenDiag (which assembles ISO-TP itself from raw CAN frames), OBD Studio lets the STN adapter do the
// segmentation (`STPX …`, `STCSEGR 1`) and parses the text it returns.

// MARK: Errors

extension AppError {
    static func serial(_ message: String) -> AppError { AppError("SERIAL_ERROR", message) }
    static func adapter(_ message: String) -> AppError { AppError("ADAPTER_ERROR", message) }
    static func validation(_ message: String) -> AppError { AppError("VALIDATION_ERROR", message) }
    static var disconnected: AppError { AppError("NOT_CONNECTED", "Diagnostický adaptér není připojený.") }
    static var workerUnavailable: AppError { AppError("WORKER_UNAVAILABLE", "Komunikační worker není dostupný.") }
}

// MARK: Events

enum LogDirection: String, Sendable, Codable { case tx, rx, system }
enum LogKind: String, Sendable, Codable { case at, obd, uds, status, error }

struct DiagnosticLogEvent: Sendable, Identifiable, Equatable {
    let id = UUID()
    var timestampMs: UInt64
    var direction: LogDirection
    var kind: LogKind
    var message: String

    init(direction: LogDirection, kind: LogKind, message: String) {
        timestampMs = UInt64(Date().timeIntervalSince1970 * 1000)
        self.direction = direction
        self.kind = kind
        self.message = message
    }
}

typealias DiagnosticLogSink = @Sendable (DiagnosticLogEvent) -> Void

enum ConnectionState: String, Sendable, Codable {
    case disconnected, connecting, busReady, error
}

struct ConnectionStateEvent: Sendable {
    var state: ConnectionState
    var detail: String?
}

typealias ConnectionStateSink = @Sendable (ConnectionStateEvent) -> Void

// MARK: STN reply

/// A reply from the adapter with the echo and the prompt removed. Adapter error markers become errors.
struct StnReply: Equatable, Sendable {
    var raw: String
    var lines: [String]

    private static let errorMarkers = [
        "?", "NO DATA", "UNABLE TO CONNECT", "CAN ERROR", "BUS BUSY", "STOPPED", "BUFFER FULL", "OUT OF MEMORY", "UART RX OVERFLOW",
    ]

    static func parse(_ raw: String, command: String) throws -> StnReply {
        let lines = raw.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != ">" && $0.caseInsensitiveCompare(command) != .orderedSame }

        if let marker = lines.first(where: { line in errorMarkers.contains { $0.caseInsensitiveCompare(line) == .orderedSame } }) {
            throw AppError.adapter("STN odmítl příkaz \(command): \(marker)")
        }
        return StnReply(raw: raw, lines: lines)
    }

    func requireOk(_ command: String) throws {
        guard lines.contains(where: { $0.caseInsensitiveCompare("OK") == .orderedSame }) else {
            throw AppError.adapter("Příkaz \(command) nevrátil OK: \(lines.joined(separator: " | "))")
        }
    }

    func firstValue(_ command: String) throws -> String {
        guard let line = lines.first(where: { $0.caseInsensitiveCompare("OK") != .orderedSame && $0.caseInsensitiveCompare("SEARCHING...") != .orderedSame }) else {
            throw AppError.adapter("Příkaz \(command) nevrátil očekávanou hodnotu.")
        }
        return line
    }
}

// MARK: UDS

enum UdsPolicy {
    /// The read-only UDS services: ReadDTCInformation, ReadDataByIdentifier and TesterPresent.
    static let readOnlyServices: [UInt8] = [0x19, 0x22, 0x3E]
}

struct UdsRequest: Equatable, Sendable {
    var txId: UInt32
    var rxId: UInt32
    var payloadHex: String
    var timeoutMs: UInt64?

    init(txId: UInt32, rxId: UInt32, payloadHex: String, timeoutMs: UInt64? = nil) {
        self.txId = txId
        self.rxId = rxId
        self.payloadHex = payloadHex
        self.timeoutMs = timeoutMs
    }

    func validate() throws -> ValidatedUdsRequest {
        if txId > 0x7FF || rxId > 0x7FF { throw AppError.validation("MVP podporuje pouze 11bit CAN identifikátory 0x000–0x7FF.") }
        if txId == rxId { throw AppError.validation("TX a RX CAN ID musí být odlišné.") }

        let hex = payloadHex.filter { !$0.isWhitespace }.uppercased()
        if hex.isEmpty || hex.count % 2 != 0 { throw AppError.validation("UDS payload musí obsahovat sudý počet hexadecimálních znaků.") }
        if hex.count > 8_192 || !hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            throw AppError.validation("UDS payload není platný hexadecimální řetězec nebo je příliš dlouhý.")
        }
        guard let payload = try? Hex.parse(hex) else { throw AppError.validation("UDS payload nelze dekódovat.") }

        let service = payload[0]
        if !UdsPolicy.readOnlyServices.contains(service) {
            throw AppError(
                "SERVICE_BLOCKED",
                String(format: "UDS služba 0x%02X je v read-only UDS režimu zablokovaná. Povoleny jsou 0x19, 0x22 a 0x3E.", service))
        }
        return ValidatedUdsRequest(txId: txId, rxId: rxId, payloadHex: hex, payload: payload, timeoutMs: min(max(timeoutMs ?? 1_000, 100), 10_000))
    }
}

struct ValidatedUdsRequest: Equatable, Sendable {
    var txId: UInt32
    var rxId: UInt32
    var payloadHex: String
    var payload: [UInt8]
    var timeoutMs: UInt64
}

struct NegativeResponse: Equatable, Sendable {
    var requestedService: String
    var code: String
    var description: String
}

enum UdsResponseStatus: String, Sendable { case positive, negative }

struct UdsResponse: Equatable, Sendable {
    var requestId: UInt64
    var txId: UInt32
    var rxId: UInt32
    var requestHex: String
    var payloadHex: String
    var status: UdsResponseStatus
    var negativeResponse: NegativeResponse?
    var rawResponse: String

    static func nrcDescription(_ code: UInt8) -> String {
        switch code {
        case 0x10: "General reject"
        case 0x11: "Service not supported"
        case 0x12: "Sub-function not supported"
        case 0x13: "Incorrect message length or invalid format"
        case 0x22: "Conditions not correct"
        case 0x31: "Request out of range"
        case 0x33: "Security access denied"
        case 0x35: "Invalid key"
        case 0x36: "Exceeded number of attempts"
        case 0x37: "Required time delay not expired"
        case 0x78: "Response pending"
        default: "Unknown negative response code"
        }
    }

    /// Picks the real answer out of the reply lines. `7F xx 78` ("response pending") lines are skipped when a later
    /// answer exists; a line is only taken if it came from the expected RX CAN ID.
    static func parse(requestId: UInt64, request: ValidatedUdsRequest, reply: StnReply) throws -> UdsResponse {
        let rxPrefix = String(format: "%03X", request.rxId)
        let payloads: [String] = reply.lines.compactMap { line in
            let compact = line.filter { $0.isASCII && $0.isHexDigit }.uppercased()
            guard compact.hasPrefix(rxPrefix) else { return nil }
            let payload = String(compact.dropFirst(rxPrefix.count))
            return payload.count >= 2 && payload.count % 2 == 0 ? payload : nil
        }
        let expectedService = request.payload[0] &+ 0x40
        let expectedPrefix = String(format: "%02X", expectedService)

        func isPending(_ payload: String) -> Bool {
            payload.hasPrefix("7F") && payload.count >= 6 && payload.dropFirst(4).prefix(2).uppercased() == "78"
        }
        guard let payloadHex = payloads.first(where: { $0.hasPrefix(expectedPrefix) }) ?? payloads.last(where: { !isPending($0) }) else {
            throw AppError.adapter(String(format: "Odpověď neobsahuje očekávané RX CAN ID 0x%03X.", request.rxId))
        }
        guard let payload = try? Hex.parse(payloadHex) else { throw AppError.adapter("UDS odpověď obsahuje neplatná hex data.") }

        var negative: NegativeResponse?
        if payload.first == 0x7F, payload.count >= 3 {
            negative = NegativeResponse(
                requestedService: String(format: "%02X", payload[1]), code: String(format: "%02X", payload[2]), description: nrcDescription(payload[2]))
        } else if payload.first != expectedService {
            throw AppError.adapter(String(format: "Neočekávaná UDS služba v odpovědi: očekávána 0x%02X.", expectedService))
        }

        return UdsResponse(
            requestId: requestId, txId: request.txId, rxId: request.rxId, requestHex: request.payloadHex, payloadHex: payloadHex,
            status: negative == nil ? .positive : .negative, negativeResponse: negative, rawResponse: reply.raw)
    }
}

// MARK: Standard OBD-II

enum StandardObdQuery: String, Sendable, Codable, CaseIterable {
    case supportedPids
    case vehicleIdentificationNumber
    case storedDiagnosticTroubleCodes

    struct Request: Equatable, Sendable {
        var query: StandardObdQuery
        var payloadHex: String
        var expectedResponseService: UInt8
        var timeoutMs: UInt64
    }

    func request() -> Request {
        let (payload, service): (String, UInt8) =
            switch self {
            case .supportedPids: ("0100", 0x41)
            case .vehicleIdentificationNumber: ("0902", 0x49)
            case .storedDiagnosticTroubleCodes: ("03", 0x43)
            }
        // The first request may start a search across all the legislated protocols.
        return Request(query: self, payloadHex: payload, expectedResponseService: service, timeoutMs: 12_000)
    }
}

struct StandardObdResponse: Equatable, Sendable {
    var requestId: UInt64
    var query: StandardObdQuery
    var requestHex: String
    var payloads: [String]
    var detectedProtocol: String?
    var vin: String?
    var diagnosticTroubleCodes: [String]
    var rawResponse: String

    static func parse(requestId: UInt64, request: StandardObdQuery.Request, reply: StnReply, detectedProtocol: String?) throws -> StandardObdResponse {
        let expectedPrefix = String(format: "%02X", request.expectedResponseService)
        var payloads: [String] = []
        var segmented = ""

        for line in reply.lines {
            if line.caseInsensitiveCompare("SEARCHING...") == .orderedSame || line.caseInsensitiveCompare("OK") == .orderedSame { continue }

            if let colon = line.firstIndex(of: ":") {
                let sequence = line[..<colon].trimmingCharacters(in: .whitespaces)
                if sequence.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                    if let compact = compactHexLine(String(line[line.index(after: colon)...])) { segmented += compact }
                    continue
                }
            }
            // An adapter may print only an odd length before a segmented reply (e.g. 014); compactHexLine filters it.
            // A short "43" is on the contrary a valid Mode 03 answer with no stored faults.
            if let compact = compactHexLine(line) { payloads.append(compact) }
        }
        if !segmented.isEmpty { payloads.append(segmented) }

        payloads = payloads.filter { $0.hasPrefix(expectedPrefix) }
        guard !payloads.isEmpty else { throw AppError.adapter("OBD-II odpověď neobsahuje očekávanou službu 0x\(expectedPrefix).") }

        let vin = request.query == .vehicleIdentificationNumber ? payloads.compactMap(decodeVin).first : nil
        let dtcs = request.query == .storedDiagnosticTroubleCodes ? payloads.flatMap(decodeDtcs) : []

        return StandardObdResponse(
            requestId: requestId, query: request.query, requestHex: request.payloadHex, payloads: payloads, detectedProtocol: detectedProtocol, vin: vin,
            diagnosticTroubleCodes: dtcs, rawResponse: reply.raw)
    }

    private static func compactHexLine(_ line: String) -> String? {
        guard line.allSatisfy({ ($0.isASCII && $0.isHexDigit) || $0.isWhitespace }) else { return nil }
        let compact = line.filter { $0.isASCII && $0.isHexDigit }.uppercased()
        return !compact.isEmpty && compact.count % 2 == 0 ? compact : nil
    }

    private static func decodeVin(_ payload: String) -> String? {
        guard let bytes = try? Hex.parse(payload), bytes.count >= 4, Array(bytes.prefix(3)) == [0x49, 0x02, 0x01] else { return nil }
        let vin = String(bytes.dropFirst(3).filter { $0 != 0 }.map { Character(UnicodeScalar($0)) })
        return vin.count == 17 && vin.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? vin : nil
    }

    private static func decodeDtcs(_ payload: String) -> [String] {
        guard let bytes = try? Hex.parse(payload), bytes.first == 0x43 else { return [] }
        let systems: [Character] = ["P", "C", "B", "U"]
        let body = Array(bytes.dropFirst())
        return stride(from: 0, to: body.count - body.count % 2, by: 2).compactMap { i in
            let (a, b) = (body[i], body[i + 1])
            if a == 0 && b == 0 { return nil }
            return "\(systems[Int(a >> 6)])\((a >> 4) & 0x03)" + String(format: "%X%X%X", a & 0x0F, b >> 4, b & 0x0F)
        }
    }
}
