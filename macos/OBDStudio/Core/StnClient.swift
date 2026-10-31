import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/adapter/stn/client.rs: the STN command client — initialisation per profile, target
// selection, and the typed internal paths for standard OBD-II, UDS and the single state-changing operation, Mode 04.

struct AdapterIdentity: Equatable, Sendable {
    var hardware: String
    var firmware: String
    var voltage: Float?
    var protocolName: String
    var canBitrate: UInt32?
}

final class StnClient {
    private let transport: any StnTransport
    private let log: DiagnosticLogSink

    init(transport: any StnTransport, log: @escaping DiagnosticLogSink) {
        self.transport = transport
        self.log = log
    }

    func initialize(profile: DiagnosticProfile) throws -> AdapterIdentity {
        try transport.clearInput()

        let reset = try transact("ATZ", timeout: 2.5, kind: .at)
        if reset.lines.isEmpty { throw AppError.adapter("ATZ nevrátil identifikaci adaptéru.") }

        for command in ["ATE0", "ATL0", "ATS0", "ATD0"] { try commandOk(command) }

        let hardware = try queryValue("STDI")
        let firmware = try queryValue("STI")
        let voltage = Self.parseVoltage(try queryValue("STVR"))

        let protocolName: String
        var bitrate: UInt32?
        switch profile {
        case .genericObd2:
            for command in ["ATH0", "ATAL", "ATAT1", "ATCAF1", "ATCFC1", "STPTO 1500", "ATSP0"] { try commandOk(command) }
            protocolName = "AUTO · OBD-II/EOBD/JOBD"
        case .vwMqb:
            try commandOk("ATH1")
            try commandOk("STP 33")
            guard let rate = UInt32(try queryValue("STPBRR")) else { throw AppError.adapter("STPBRR nevrátil platnou CAN rychlost.") }
            if rate != 500_000 { throw AppError.adapter("Očekávána CAN rychlost 500000 bps, adaptér hlásí \(rate) bps.") }
            for command in ["STCAF 0", "ATCAF1", "ATCFC1", "ATAL", "ATAT1", "STCSEGR 1", "STCSEGT 1", "STPTO 1000", "STPO"] { try commandOk(command) }
            protocolName = "ISO 15765 · 11-bit HS-CAN"
            bitrate = rate
        }
        return AdapterIdentity(hardware: hardware, firmware: firmware, voltage: voltage, protocolName: protocolName, canBitrate: bitrate)
    }

    func sendStandardObd(_ request: StandardObdQuery.Request) throws -> StnReply {
        try transact(request.payloadHex, timeout: Double(request.timeoutMs) / 1000, kind: .obd)
    }

    /// A typed internal path for legislated Mode 01. The caller supplies only the PID, so this method cannot be used
    /// to get around the read-only boundary and send Mode 04 or a manufacturer-specific write.
    func sendStandardCurrentDataPid(_ pid: UInt8, timeoutMs: UInt64) throws -> StnReply {
        try transact(String(format: "01%02X", pid), timeout: Double(min(max(timeoutMs, 100), 12_000)) / 1000, kind: .obd)
    }

    /// Mode 01 physically addressed to the engine ECU of the active MQB profile.
    func sendPhysicalCurrentDataPid(txId: UInt32, pid: UInt8, timeoutMs: UInt64) throws -> StnReply {
        let timeout = min(max(timeoutMs, 100), 10_000)
        let command = String(format: "STPX h:%03X,d:01%02X,t:%llu,r:1", txId, pid, timeout)
        return try transact(command, timeout: Double(timeout + 500) / 1000, kind: .obd)
    }

    func detectedProtocol() -> String? { try? queryValue("STPRS") }

    func supplyVoltage() throws -> Float {
        guard let voltage = Self.parseVoltage(try queryValue("STVR")) else { throw AppError.adapter("Adaptér nevrátil platné napětí vozidla.") }
        return voltage
    }

    /// A firmly typed standard Mode 04. The caller cannot supply another payload; manufacturer-specific UDS clearing
    /// does not go this way.
    func clearEmissionDtcs() throws -> StnReply {
        let reply = try transact("04", timeout: 5, kind: .obd)
        let positive = reply.lines.contains { line in
            line.filter { $0.isASCII && $0.isHexDigit }.uppercased().hasPrefix("44")
        }
        guard positive else { throw AppError.adapter("Vozidlo nepotvrdilo vymazání emisních DTC odpovědí Mode 44.") }
        return reply
    }

    func sendUds(_ request: ValidatedUdsRequest) throws -> StnReply {
        try selectTarget(txId: request.txId, rxId: request.rxId)
        return try sendUdsToSelectedTarget(request)
    }

    func selectTarget(txId: UInt32, rxId: UInt32) throws {
        let commands = [
            "STPC", String(format: "ATSH %03X", txId), String(format: "ATCRA %03X", rxId), "STFFCC", String(format: "STFFCA %03X,7FF", rxId), "STCFCPC",
            String(format: "STCFCPA %03X,%03X", txId, rxId), "STPO",
        ]
        for command in commands { try commandOk(command) }
    }

    func sendUdsToSelectedTarget(_ request: ValidatedUdsRequest) throws -> StnReply {
        let command = String(format: "STPX h:%03X,d:%@,t:%llu,r:1", request.txId, request.payloadHex, request.timeoutMs)
        return try transact(command, timeout: Double(request.timeoutMs + 500) / 1000, kind: .uds)
    }

    func closeProtocol() { _ = try? transact("STPC", timeout: 0.5, kind: .at) }

    // MARK: Plumbing

    private func commandOk(_ command: String) throws {
        try transact(command, timeout: 1.5, kind: .at).requireOk(command)
    }

    private func queryValue(_ command: String) throws -> String {
        try transact(command, timeout: 1.5, kind: .at).firstValue(command)
    }

    private func transact(_ command: String, timeout: TimeInterval, kind: LogKind) throws -> StnReply {
        log(DiagnosticLogEvent(direction: .tx, kind: kind, message: command))
        let raw = try transport.exchange(command, timeout: timeout)
        log(DiagnosticLogEvent(direction: .rx, kind: kind, message: raw.replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
        return try StnReply.parse(raw, command: command)
    }

    static func parseVoltage(_ value: String) -> Float? {
        var text = value.trimmingCharacters(in: .whitespaces)
        while let last = text.last, last == "V" || last == "v" { text.removeLast() }
        return Float(text)
    }
}
