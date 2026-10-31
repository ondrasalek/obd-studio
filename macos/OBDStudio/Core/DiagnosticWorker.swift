import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/transport/serial/worker.rs. `DiagnosticCore` owns the transport and the active profile
// and is deliberately synchronous; `DiagnosticWorker` confines it to one serial queue so the app never talks to the
// adapter from two places at once. Every operation checks the active profile before it touches the bus.

struct ConnectionInfo: Equatable, Sendable {
    var path: String
    var transport: String
    var simulated: Bool
    var profile: DiagnosticProfile
    var profileDefinition: String
    var profileStatus: String
    var hardware: String
    var firmware: String
    var voltage: Float?
    var protocolName: String
    var canBitrate: UInt32?
    var busReady: Bool
}

struct ServiceOperationResult: Equatable, Sendable {
    var operationId: String
    var completed: Bool
    var voltage: Float
    var detail: String
    var rawResponse: String
}

enum ClearDtcPolicy {
    static let confirmationPhrase = "SMAZAT EMISNI DTC"
    static let minimumVoltage: Float = 12.0
    static let engineOffRpm = 100.0

    static func validateRequest(confirmation: String, profile: DiagnosticProfile?) throws {
        if confirmation != confirmationPhrase {
            throw AppError("CONFIRMATION_REQUIRED", "Pro potvrzení napište přesně „SMAZAT EMISNI DTC“.")
        }
        if profile != .genericObd2 {
            throw AppError(
                "PROFILE_MISMATCH",
                "Standardní Mode 04 je dostupný pouze v univerzálním OBD-II profilu. UDS závady jednotlivých jednotek se nemažou.")
        }
    }

    static func validateVehicleState(voltage: Float, rpm: Double) throws {
        if voltage < minimumVoltage {
            throw AppError("LOW_VOLTAGE", String(format: "Napětí %.2f V je pod bezpečnou hranicí 12,0 V.", voltage))
        }
        if rpm >= engineOffRpm {
            throw AppError("ENGINE_RUNNING", String(format: "Motor běží (%.0f rpm). Vypněte motor a ponechte zapnuté zapalování.", rpm))
        }
    }
}

final class DiagnosticCore {
    private var transport: (any StnTransport)?
    private var client: StnClient?
    private(set) var profile: DiagnosticProfile?
    private var nextRequestId: UInt64 = 1
    private let log: DiagnosticLogSink
    private let stateSink: ConnectionStateSink
    private let manifestOverride: [DiagnosticProfile: ProfileManifest]

    init(log: @escaping DiagnosticLogSink, state: @escaping ConnectionStateSink, manifests: [DiagnosticProfile: ProfileManifest] = [:]) {
        self.log = log
        stateSink = state
        manifestOverride = manifests
    }

    private func status(_ message: String) { log(DiagnosticLogEvent(direction: .system, kind: .status, message: message)) }

    private func manifest(_ profile: DiagnosticProfile) throws -> ProfileManifest {
        try manifestOverride[profile] ?? ProfileManifests.manifest(for: profile)
    }

    private func takeRequestId() -> UInt64 {
        defer { nextRequestId = nextRequestId &+ 1 }
        return nextRequestId
    }

    /// Reports an error to the log (and to the connection state for connection-level operations), then rethrows it.
    private func report<T>(connectionRelated: Bool, _ body: () throws -> T) throws -> T {
        do { return try body() } catch let error as AppError {
            if connectionRelated { stateSink(ConnectionStateEvent(state: .error, detail: error.message)) }
            log(DiagnosticLogEvent(direction: .system, kind: .error, message: "\(error.code): \(error.message)"))
            throw error
        }
    }

    // MARK: Connection

    func connect(path: String, profile: DiagnosticProfile) throws -> ConnectionInfo {
        try report(connectionRelated: true) {
            if transport != nil { try disconnectInternal() }
            stateSink(ConnectionStateEvent(state: .connecting, detail: path))
            status("Otevírám \(path) @ 115200 8-N-1")
            return try connect(transport: try SerialStnTransport(path: path), path: path, profile: profile)
        }
    }

    func connectDemo(profile: DiagnosticProfile) throws -> ConnectionInfo {
        try report(connectionRelated: true) {
            if transport != nil { try disconnectInternal() }
            let path = "demo://\(profile.slug)"
            stateSink(ConnectionStateEvent(state: .connecting, detail: path))
            status("Spouštím offline demo relaci: \(profile.displayName).")
            return try connect(transport: DemoStnTransport(profile: profile), path: path, profile: profile)
        }
    }

    /// Connects over an already opened transport (also the seam used by tests).
    func connect(transport: any StnTransport, path: String, profile: DiagnosticProfile) throws -> ConnectionInfo {
        let manifest = try manifest(profile)
        let client = StnClient(transport: transport, log: log)
        let identity = try client.initialize(profile: profile)
        let info = ConnectionInfo(
            path: path, transport: transport.transportDescription, simulated: transport.isSimulated, profile: profile,
            profileDefinition: "\(manifest.id) v\(manifest.version)", profileStatus: manifest.status.displayName, hardware: identity.hardware,
            firmware: identity.firmware, voltage: identity.voltage, protocolName: identity.protocolName, canBitrate: identity.canBitrate, busReady: true)
        self.transport = transport
        self.client = client
        self.profile = profile
        stateSink(ConnectionStateEvent(state: .busReady, detail: "\(info.hardware) · \(info.protocolName)"))
        status("Adaptér je připravený: \(profile.displayName).")
        return info
    }

    func disconnect() throws {
        try report(connectionRelated: true) { try disconnectInternal() }
    }

    private func disconnectInternal() throws {
        client?.closeProtocol()
        transport = nil
        client = nil
        profile = nil
        stateSink(ConnectionStateEvent(state: .disconnected, detail: nil))
        status("Diagnostický adaptér byl odpojen.")
    }

    private func requireClient() throws -> StnClient {
        guard let client else { throw AppError.disconnected }
        return client
    }

    private func requireMqb(_ message: String) throws {
        if profile != .vwMqb { throw AppError("PROFILE_MISMATCH", message) }
    }

    // MARK: Raw requests

    func sendUds(_ request: UdsRequest) throws -> UdsResponse {
        try report(connectionRelated: false) {
            let client = try requireClient()
            try requireMqb("UDS profil MQB není aktivní. Odpojte adaptér a zvolte Volkswagen Group MQB.")
            let validated = try request.validate()
            let id = takeRequestId()
            return try UdsResponse.parse(requestId: id, request: validated, reply: try client.sendUds(validated))
        }
    }

    func sendStandardObd(_ query: StandardObdQuery) throws -> StandardObdResponse {
        try report(connectionRelated: false) {
            let client = try requireClient()
            if profile != .genericObd2 {
                throw AppError("PROFILE_MISMATCH", "Standardní OBD-II profil není aktivní. Odpojte adaptér a zvolte univerzální režim.")
            }
            let request = query.request()
            let id = takeRequestId()
            let reply = try client.sendStandardObd(request)
            return try StandardObdResponse.parse(requestId: id, request: request, reply: reply, detectedProtocol: client.detectedProtocol())
        }
    }

    // MARK: Live data

    func readLiveData(_ group: LiveDataGroup) throws -> LiveDataSnapshot {
        try report(connectionRelated: false) {
            let client = try requireClient()
            guard let profile else { throw AppError.disconnected }
            if profile == .genericObd2 || Signals.definitions(for: group).isEmpty {
                return try readStandardLiveData(group, client: client, physicallyAddressed: profile == .vwMqb)
            }

            let manifest = try manifest(profile)
            let simulated = transport?.isSimulated ?? false
            try client.selectTarget(txId: engineTxId, rxId: engineRxId)
            let (verification, values) = try VerifiedLiveData.readMqbValues(group: group, manifest: manifest, simulated: simulated) { did in
                let request = try UdsRequest(txId: engineTxId, rxId: engineRxId, payloadHex: String(format: "22%04X", did), timeoutMs: 1_500).validate()
                let id = takeRequestId()
                return try UdsResponse.parse(requestId: id, request: request, reply: try client.sendUdsToSelectedTarget(request))
            }
            let available = values.filter { $0.status == .available }.count
            status("\(group.displayName): načteno \(available)/\(values.count) živých hodnot. \(verification.detail)")
            return LiveDataSnapshot(
                group: group, ecuName: "01 · Řídicí jednotka motoru", txId: engineTxId, rxId: engineRxId, capturedAtMs: Self.nowMs(),
                verification: verification, values: values)
        }
    }

    private func readStandardLiveData(_ group: LiveDataGroup, client: StnClient, physicallyAddressed: Bool) throws -> LiveDataSnapshot {
        let manifest = try manifest(.genericObd2)
        let definitions = ObdSignals.definitions(for: group)
        if definitions.isEmpty {
            throw AppError("UNSUPPORTED_GROUP", "Aktivní profil pro tuto skupinu nemá žádné bezpečně definované hodnoty.")
        }
        let verification = LiveDataVerification.standard(manifest: manifest, simulated: transport?.isSimulated ?? false)
        if physicallyAddressed { try client.selectTarget(txId: engineTxId, rxId: engineRxId) }

        var values: [LiveDataValue] = []
        for definition in definitions {
            do {
                let reply =
                    physicallyAddressed
                    ? try client.sendPhysicalCurrentDataPid(txId: engineTxId, pid: definition.pid, timeoutMs: 1_500)
                    : try client.sendStandardCurrentDataPid(definition.pid, timeoutMs: 3_000)
                values.append(definition.decode(reply))
            } catch let error as AppError {
                // A lost port is a connection failure, not an unsupported PID.
                if error.code == "SERIAL_ERROR" { throw error }
                let unsupported = error.code == "ADAPTER_ERROR" && (error.message.contains("NO DATA") || error.message.contains("UNABLE TO CONNECT"))
                values.append(definition.unavailable(unsupported ? .unsupported : .error, detail: error.message, raw: nil))
            }
        }
        let available = values.filter { $0.status == .available }.count
        status("\(group.displayName) · OBD-II: načteno \(available)/\(values.count) hodnot.")
        return LiveDataSnapshot(
            group: group, ecuName: "Motorová ECU · legislativní OBD-II", txId: engineTxId, rxId: engineRxId, capturedAtMs: Self.nowMs(),
            verification: verification, values: values)
    }

    // MARK: Clearing DTCs (the single state-changing operation)

    func clearEmissionDtcs(confirmation: String) throws -> ServiceOperationResult {
        try report(connectionRelated: false) {
            try ClearDtcPolicy.validateRequest(confirmation: confirmation, profile: profile)
            let client = try requireClient()
            let voltage = try client.supplyVoltage()
            let rpmReply = try client.sendStandardCurrentDataPid(0x0C, timeoutMs: 3_000)
            guard let rpm = ObdSignals.engineRpm(from: rpmReply) else {
                throw AppError("ENGINE_STATE_UNKNOWN", "Nelze ověřit otáčky motoru; mazání DTC bylo z bezpečnostních důvodů zablokováno.")
            }
            try ClearDtcPolicy.validateVehicleState(voltage: voltage, rpm: rpm)
            let reply = try client.clearEmissionDtcs()
            status("Emisní OBD-II DTC byly vymazány. Readiness monitory se mohou vrátit do stavu nedokončeno.")
            return ServiceOperationResult(
                operationId: "clear-emission-dtcs", completed: true, voltage: voltage,
                detail: "Emisní DTC byly vymazány. Proveďte nový scan a ověřte, zda se závada nevrací.", rawResponse: reply.raw)
        }
    }

    // MARK: Control units

    func scanControlUnits(_ area: ControlUnitArea) throws -> ControlUnitAreaSnapshot {
        try report(connectionRelated: false) {
            let client = try requireClient()
            try requireMqb("Scan řídicích jednotek vyžaduje profil Volkswagen Group MQB.")
            let definitions = ControlUnits.definitions(for: area)
            var units: [ControlUnitInfo] = []

            for definition in definitions {
                var info = ControlUnitInfo(
                    key: definition.key, address: definition.address, name: definition.name, txId: definition.txId, rxId: definition.rxId,
                    status: .notDetected, partNumber: nil, softwareVersion: nil, dtcCount: nil, dtcs: [], detail: nil)
                do { try client.selectTarget(txId: definition.txId, rxId: definition.rxId) } catch let error as AppError {
                    if error.code == "SERIAL_ERROR" { throw error }
                    info.status = .error
                    info.detail = error.message
                    units.append(info)
                    continue
                }

                do {
                    let response = try readUnitRequest(client, definition, String(format: "22%04X", 0xF187))
                    info.status = .detected
                    if let negative = response.negativeResponse {
                        info.detail = "Jednotka odpověděla, identifikátor F187 však odmítla (NRC \(negative.code))."
                    } else {
                        info.partNumber = ControlUnits.decodeAsciiIdentifier(response.payloadHex, did: 0xF187)
                    }
                } catch let error as AppError {
                    if error.code == "SERIAL_ERROR" { throw error }
                    info.status = .notDetected
                    info.detail = "Jednotka na této adrese neodpověděla. Ve výbavě vozidla nemusí být instalovaná."
                }

                if info.status == .detected {
                    do {
                        let response = try readUnitRequest(client, definition, "22F189")
                        if response.negativeResponse == nil { info.softwareVersion = ControlUnits.decodeAsciiIdentifier(response.payloadHex, did: 0xF189) }
                    } catch let error as AppError where error.code == "SERIAL_ERROR" { throw error } catch {}

                    do {
                        let response = try readUnitRequest(client, definition, ControlUnits.confirmedDtcListRequest)
                        if response.negativeResponse == nil, let dtcs = ControlUnits.decodeDtcList(response.payloadHex) {
                            info.dtcCount = dtcs.count
                            info.dtcs = dtcs
                        }
                    } catch let error as AppError where error.code == "SERIAL_ERROR" { throw error } catch {}
                }
                units.append(info)
            }

            let detected = units.filter { $0.status == .detected }.count
            status("\(area.displayName): nalezeno \(detected)/\(units.count) řídicích jednotek.")
            return ControlUnitAreaSnapshot(area: area, capturedAtMs: Self.nowMs(), units: units)
        }
    }

    func probeDids(area: ControlUnitArea, unitKey: String, dids: [UInt16]) throws -> DidProbeSnapshot {
        try report(connectionRelated: false) {
            let client = try requireClient()
            try requireMqb("Průzkum DID vyžaduje profil Volkswagen Group MQB.")
            let definition = try ControlUnits.findDefinition(area: area, unitKey: unitKey)
            let dids = try ControlUnits.validateProbeDids(dids)
            try client.selectTarget(txId: definition.txId, rxId: definition.rxId)

            var values: [DidProbeValue] = []
            for did in dids {
                do {
                    let response = try readUnitRequest(client, definition, String(format: "22%04X", did))
                    values.append(Self.probeValue(did: did, response: response))
                } catch let error as AppError {
                    if error.code == "SERIAL_ERROR" { throw error }
                    values.append(DidProbeValue(did: String(format: "%04X", did), status: .error, dataHex: nil, payloadHex: nil, rawResponse: nil, detail: error.message))
                }
            }
            let readable = values.filter { $0.status == .readable }.count
            status("\(area.displayName) · \(definition.name): čitelných \(readable)/\(values.count) zadaných DID.")
            return DidProbeSnapshot(
                area: area, unitKey: definition.key, unitName: definition.name, address: definition.address, txId: definition.txId, rxId: definition.rxId,
                capturedAtMs: Self.nowMs(), values: values)
        }
    }

    private func readUnitRequest(_ client: StnClient, _ definition: ControlUnitDefinition, _ payloadHex: String) throws -> UdsResponse {
        let request = try UdsRequest(txId: definition.txId, rxId: definition.rxId, payloadHex: payloadHex, timeoutMs: 800).validate()
        let id = takeRequestId()
        return try UdsResponse.parse(requestId: id, request: request, reply: try client.sendUdsToSelectedTarget(request))
    }

    static func probeValue(did: UInt16, response: UdsResponse) -> DidProbeValue {
        let didHex = String(format: "%04X", did)
        if let negative = response.negativeResponse {
            let unsupported = ["11", "12", "31"].contains(negative.code)
            return DidProbeValue(
                did: didHex, status: unsupported ? .unsupported : .rejected, dataHex: nil, payloadHex: response.payloadHex, rawResponse: response.rawResponse,
                detail: "NRC \(negative.code) · \(negative.description)")
        }
        if let data = ControlUnits.extractDidData(response.payloadHex, did: did) {
            return DidProbeValue(
                did: didHex, status: .readable, dataHex: data, payloadHex: response.payloadHex, rawResponse: response.rawResponse,
                detail: "ECU odpověděla; význam a jednotka raw dat zatím nejsou potvrzené profilem.")
        }
        return DidProbeValue(
            did: didHex, status: .error, dataHex: nil, payloadHex: response.payloadHex, rawResponse: response.rawResponse,
            detail: "Odpověď neobsahuje očekávané echo požadovaného DID.")
    }

    private static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }
}

/// Confines a `DiagnosticCore` to a single serial queue and exposes it as async calls.
final class DiagnosticWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.ondrejsalek.obdstudio.serial-worker")
    private let core: DiagnosticCore

    init(log: @escaping DiagnosticLogSink, state: @escaping ConnectionStateSink) {
        core = DiagnosticCore(log: log, state: state)
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable (DiagnosticCore) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [core] in
                continuation.resume(with: Result { try body(core) })
            }
        }
    }

    func connect(path: String, profile: DiagnosticProfile) async throws -> ConnectionInfo { try await run { try $0.connect(path: path, profile: profile) } }
    func connectDemo(profile: DiagnosticProfile) async throws -> ConnectionInfo { try await run { try $0.connectDemo(profile: profile) } }
    func disconnect() async throws { try await run { try $0.disconnect() } }
    func sendUds(_ request: UdsRequest) async throws -> UdsResponse { try await run { try $0.sendUds(request) } }
    func sendStandardObd(_ query: StandardObdQuery) async throws -> StandardObdResponse { try await run { try $0.sendStandardObd(query) } }
    func readLiveData(_ group: LiveDataGroup) async throws -> LiveDataSnapshot { try await run { try $0.readLiveData(group) } }
    func scanControlUnits(_ area: ControlUnitArea) async throws -> ControlUnitAreaSnapshot { try await run { try $0.scanControlUnits(area) } }
    func probeDids(area: ControlUnitArea, unitKey: String, dids: [UInt16]) async throws -> DidProbeSnapshot {
        try await run { try $0.probeDids(area: area, unitKey: unitKey, dids: dids) }
    }
    func clearEmissionDtcs(confirmation: String) async throws -> ServiceOperationResult { try await run { try $0.clearEmissionDtcs(confirmation: confirmation) } }
}
