import SwiftUI

struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView {
            LiveDataPanel().tabItem { Label("Živá data", systemImage: "gauge.with.dots.needle.50percent") }
            if model.connection?.profile == .vwMqb {
                ControlUnitPanel().tabItem { Label("Řídicí jednotky", systemImage: "cpu") }
                ProbePanel().tabItem { Label("Průzkum DID", systemImage: "magnifyingglass") }
            }
            CapabilityList(kinds: [.read, .performance]).tabItem { Label("Katalog", systemImage: "list.bullet") }
        }
    }
}

struct LiveDataPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading) {
            HStack {
                Picker("Skupina", selection: $model.liveGroup) {
                    ForEach(LiveDataGroup.allCases) { Text($0.displayName).tag($0) }
                }
                Button("Načíst") { Task { await model.readGroup(model.liveGroup) } }.disabled(!model.isConnected || model.busy)
                Toggle("Živě (1 s)", isOn: $model.liveMode).disabled(!model.isConnected)
            }
            .padding(.horizontal)
            if let snapshot = model.snapshots[model.liveGroup] {
                VerificationBanner(verification: snapshot.verification, stale: model.isStale(snapshot))
                Table(snapshot.values) {
                    TableColumn("Veličina") { Text($0.label) }
                    TableColumn("Hodnota") { v in
                        Text(v.value.map { String(format: "%.\(v.precision)f %@", $0, v.unit) } ?? "—").monospacedDigit()
                    }
                    TableColumn("Hodnocení") { v in
                        Text(v.assessment.label).foregroundStyle(color(v.assessment.level)).help(v.assessment.detail)
                    }
                    TableColumn("Zdroj") { Text($0.did).font(.system(.body, design: .monospaced)) }
                }
            } else {
                ContentUnavailableView("Žádná data", systemImage: "gauge", description: Text(model.isConnected ? "Načtěte skupinu hodnot." : "Připojte adaptér nebo spusťte demo."))
            }
        }
        .padding(.vertical)
    }

    private func color(_ level: LiveDataAssessmentLevel) -> Color {
        switch level {
        case .normal: .green
        case .information: .blue
        case .attention: .orange
        case .critical: .red
        case .unknown: .secondary
        }
    }
}

struct VerificationBanner: View {
    var verification: LiveDataVerification
    var stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("\(verification.status.rawValue) · \(verification.profileId) v\(verification.profileVersion)", systemImage: "checkmark.shield")
                .font(.caption.bold())
            Text(verification.detail).font(.caption).foregroundStyle(.secondary)
            if stale { Text("Data jsou starší než 30 s.").font(.caption).foregroundStyle(.orange) }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal)
    }
}

struct ControlUnitPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Button("Skenovat všech 10 oblastí") { Task { await model.scanAllAreas() } }.disabled(model.scanning || model.busy)
                if model.scanning { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal)
            List {
                ForEach(ControlUnitArea.allCases) { area in
                    Section(area.displayName) {
                        if let snapshot = model.areaSnapshots[area] {
                            ForEach(snapshot.units) { unit in
                                VStack(alignment: .leading) {
                                    HStack {
                                        Text("\(unit.address) · \(unit.name)").bold()
                                        Spacer()
                                        Text(unit.status.rawValue).foregroundStyle(unit.status == .detected ? .green : .secondary)
                                    }
                                    if let part = unit.partNumber { Text("Díl \(part)\(unit.softwareVersion.map { " · SW \($0)" } ?? "")").font(.caption) }
                                    if let count = unit.dtcCount { Text("DTC: \(count)").font(.caption) }
                                    ForEach(unit.dtcs, id: \.raw) { Text("\($0.code) · \($0.raw) · stav \(String(format: "%02X", $0.status))").font(.system(.caption, design: .monospaced)) }
                                    if let detail = unit.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        } else {
                            Text("Neskenováno").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(.vertical)
    }
}

struct ProbePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading) {
            Form {
                Picker("Oblast", selection: $model.probeArea) { ForEach(ControlUnitArea.allCases) { Text($0.displayName).tag($0) } }
                    .onChange(of: model.probeArea) { model.probeUnitKey = ControlUnits.definitions(for: model.probeArea).first?.key ?? "" }
                Picker("Jednotka", selection: $model.probeUnitKey) {
                    ForEach(ControlUnits.definitions(for: model.probeArea), id: \.key) { Text($0.name).tag($0.key) }
                }
                TextField("DID (hex, max 16, oddělené čárkou)", text: $model.probeInput)
                Button("Číst DID (pouze 0x22)") { Task { await model.probe() } }.disabled(!model.isConnected || model.busy)
            }
            .formStyle(.grouped).frame(maxHeight: 200)
            if let result = model.probeResult {
                Table(result.values) {
                    TableColumn("DID") { Text($0.did).font(.system(.body, design: .monospaced)) }
                    TableColumn("Stav") { Text($0.status.rawValue) }
                    TableColumn("Data") { Text($0.dataHex ?? "—").font(.system(.body, design: .monospaced)) }
                    TableColumn("Detail") { Text($0.detail) }
                }
            }
        }
    }
}

struct CapabilityList: View {
    @Environment(AppModel.self) private var model
    var kinds: [CapabilityKind]

    var body: some View {
        let items = Capabilities.all(for: model.connection?.profile ?? model.profile).filter { kinds.contains($0.kind) }
        List(items) { item in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(item.title).bold()
                    Spacer()
                    Text(item.state.rawValue).font(.caption).foregroundStyle(item.state == .available ? .green : .secondary)
                }
                Text(item.description).font(.caption).foregroundStyle(.secondary)
                if let category = item.category { Text(category).font(.caption2).foregroundStyle(.tertiary) }
            }
        }
    }
}

struct ServiceView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Smazání emisních DTC (Mode 04)") {
                VStack(alignment: .leading) {
                    Text("Jediná zápisová operace aplikace. Vyžaduje univerzální OBD-II profil, napětí ≥ 12,0 V, vypnutý motor a přesnou frázi.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Napište SMAZAT EMISNI DTC", text: $model.clearConfirmation)
                    Button("Smazat emisní DTC", role: .destructive) { Task { await model.clearDtcs() } }
                        .disabled(!model.isConnected || model.busy || model.connection?.profile != .genericObd2
                            || model.clearConfirmation != ClearDtcPolicy.confirmationPhrase)
                    if let result = model.clearResult { Label(result.detail, systemImage: "checkmark.circle").foregroundStyle(.green) }
                }
            }
            CapabilityList(kinds: [.service])
        }
        .padding()
    }
}
