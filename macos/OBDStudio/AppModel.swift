import Foundation
import Observation
import OBDKit

// Port of obdapp's useDiagnosticSession + App.tsx: connection, live polling (1 s, one group), the full MQB scan of the
// ten control-unit areas, DID probing and the guarded Mode 04 clear.

enum WorkspaceSection: String, CaseIterable, Identifiable {
    case diagnostics, coding, service
    var id: String { rawValue }
    var title: String {
        switch self {
        case .diagnostics: "Diagnostika"
        case .coding: "Kódování"
        case .service: "Servis"
        }
    }
}

@MainActor @Observable
final class AppModel {
    private(set) var ports: [PortInfo] = []
    var selectedPort = ""
    var profile: DiagnosticProfile = .genericObd2
    private(set) var connection: ConnectionInfo?
    private(set) var state: ConnectionState = .disconnected
    private(set) var stateDetail: String?
    private(set) var log: [DiagnosticLogEvent] = []
    private(set) var busy = false
    private(set) var lastError: AppError?

    var workspace: WorkspaceSection = .diagnostics
    var liveGroup: LiveDataGroup = .engine
    private(set) var snapshots: [LiveDataGroup: LiveDataSnapshot] = [:]
    var liveMode = false { didSet { liveMode ? startLive() : stopLive() } }

    private(set) var areaSnapshots: [ControlUnitArea: ControlUnitAreaSnapshot] = [:]
    private(set) var scanning = false
    var probeArea: ControlUnitArea = .drivingModes
    var probeUnitKey = "engine"
    var probeInput = ""
    private(set) var probeResult: DidProbeSnapshot?

    var clearConfirmation = ""
    private(set) var clearResult: ServiceOperationResult?

    private var worker: DiagnosticWorker!
    private var liveTask: Task<Void, Never>?
    private static let maxLog = 500
    static let staleAfter: TimeInterval = 30

    init() {
        let (logStream, logContinuation) = AsyncStream.makeStream(of: DiagnosticLogEvent.self)
        let (stateStream, stateContinuation) = AsyncStream.makeStream(of: ConnectionStateEvent.self)
        worker = DiagnosticWorker(log: { logContinuation.yield($0) }, state: { stateContinuation.yield($0) })
        Task { [weak self] in
            for await event in logStream { self?.append(event) }
        }
        Task { [weak self] in
            for await event in stateStream {
                self?.state = event.state
                self?.stateDetail = event.detail
            }
        }
        refreshPorts()
    }

    private func append(_ event: DiagnosticLogEvent) {
        log.append(event)
        if log.count > Self.maxLog { log.removeFirst(log.count - Self.maxLog) }
    }

    var isConnected: Bool { connection != nil }
    var isSimulated: Bool { connection?.simulated ?? false }

    func refreshPorts() {
        ports = SerialPorts.list()
        if selectedPort.isEmpty || !ports.contains(where: { $0.path == selectedPort }) {
            selectedPort = ports.first { $0.likelyAdapter }?.path ?? ""
        }
    }

    // MARK: Operations

    private func perform<T>(_ body: () async throws -> T) async -> T? {
        busy = true
        defer { busy = false }
        do {
            let value = try await body()
            lastError = nil
            return value
        } catch let error as AppError {
            lastError = error
        } catch { lastError = AppError("UNKNOWN", error.localizedDescription) }
        return nil
    }

    func connect() async {
        await resetSession()
        connection = await perform { [profile, selectedPort, worker] in try await worker!.connect(path: selectedPort, profile: profile) }
    }

    func connectDemo() async {
        await resetSession()
        connection = await perform { [profile, worker] in try await worker!.connectDemo(profile: profile) }
    }

    func disconnect() async {
        liveMode = false
        _ = await perform { [worker] in try await worker!.disconnect() }
        connection = nil
        await resetSession()
    }

    private func resetSession() async {
        liveMode = false
        snapshots = [:]
        areaSnapshots = [:]
        probeResult = nil
        clearResult = nil
        if connection != nil {
            _ = await perform { [worker] in try await worker!.disconnect() }
            connection = nil
        }
    }

    func readGroup(_ group: LiveDataGroup, silent: Bool = false) async {
        guard isConnected, silent || !busy else { return }
        let run = { [worker] in try await worker!.readLiveData(group) }
        let snapshot: LiveDataSnapshot?
        if silent {
            snapshot = try? await run()
        } else {
            snapshot = await perform(run)
        }
        if let snapshot { snapshots[group] = snapshot }
    }

    func scanAllAreas() async {
        guard connection?.profile == .vwMqb, !scanning else { return }
        scanning = true
        defer { scanning = false }
        for area in ControlUnitArea.allCases {
            guard let snapshot = await perform({ [worker] in try await worker!.scanControlUnits(area) }) else { return }
            areaSnapshots[area] = snapshot
        }
    }

    func probe() async {
        let tokens = probeInput.split { $0 == "," || $0 == " " || $0 == "\n" }.map { String($0).uppercased().replacingOccurrences(of: "0X", with: "") }
        var dids: [UInt16] = []
        for token in tokens {
            guard token.count == 4, let did = UInt16(token, radix: 16) else {
                lastError = .validation("DID „\(token)“ není čtyřmístné hex číslo.")
                return
            }
            dids.append(did)
        }
        probeResult = await perform { [probeArea, probeUnitKey, worker] in try await worker!.probeDids(area: probeArea, unitKey: probeUnitKey, dids: dids) }
    }

    func clearDtcs() async {
        clearResult = await perform { [clearConfirmation, worker] in try await worker!.clearEmissionDtcs(confirmation: clearConfirmation) }
        if clearResult != nil { clearConfirmation = "" }
    }

    // MARK: Live mode

    private func startLive() {
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isConnected else { return }
                if !self.busy && !self.scanning { await self.readGroup(self.liveGroup, silent: true) }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stopLive() { liveTask?.cancel(); liveTask = nil }

    func isStale(_ snapshot: LiveDataSnapshot, now: Date = .now) -> Bool {
        now.timeIntervalSince1970 - Double(snapshot.capturedAtMs) / 1000 > Self.staleAfter
    }
}
