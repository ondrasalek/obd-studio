import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            ConnectionPanel().navigationSplitViewColumnWidth(min: 250, ideal: 280)
        } detail: {
            VStack(spacing: 0) {
                Picker("Pracovní prostor", selection: $model.workspace) {
                    ForEach(WorkspaceSection.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).padding()
                if let error = model.lastError {
                    Label("\(error.code): \(error.message)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                }
                Group {
                    switch model.workspace {
                    case .diagnostics: DiagnosticsView()
                    case .coding: CapabilityList(kinds: [.coding])
                    case .service: ServiceView()
                    }
                }
                Divider()
                ConsoleView().frame(height: 160)
                StatusBar()
            }
        }
    }
}

struct ConnectionPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Profil") {
                Picker("Profil", selection: $model.profile) {
                    ForEach(DiagnosticProfile.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden().disabled(model.isConnected)
            }
            Section("Adaptér") {
                Picker("Port", selection: $model.selectedPort) {
                    if model.selectedPort.isEmpty { Text(model.ports.isEmpty ? "Žádný port" : "Vyberte port…").tag("") }
                    ForEach(model.ports, id: \.path) { Text($0.label).tag($0.path) }
                }
                .disabled(model.isConnected)
                Button("Obnovit porty", systemImage: "arrow.clockwise") { model.refreshPorts() }.disabled(model.isConnected)
                if model.isConnected {
                    Button("Odpojit", role: .destructive) { Task { await model.disconnect() } }
                } else {
                    Button("Připojit") { Task { await model.connect() } }.disabled(model.selectedPort.isEmpty || model.busy)
                    Button("Offline demo") { Task { await model.connectDemo() } }.disabled(model.busy)
                }
            }
            if let info = model.connection {
                Section("Relace") {
                    LabeledContent("Adaptér", value: info.hardware)
                    LabeledContent("Firmware", value: info.firmware)
                    LabeledContent("Protokol", value: info.protocolName)
                    LabeledContent("Napětí", value: info.voltage.map { String(format: "%.2f V", $0) } ?? "—")
                    LabeledContent("Profil", value: "\(info.profileDefinition) · \(info.profileStatus)")
                    if info.simulated { Label("Simulovaná data", systemImage: "testtube.2").foregroundStyle(.orange) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(model.state.rawValue)
            if let detail = model.stateDetail { Text(detail).foregroundStyle(.secondary) }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
        }
        .font(.caption).padding(.horizontal).padding(.vertical, 6).background(.bar)
    }

    private var color: Color {
        switch model.state {
        case .busReady: .green
        case .connecting: .orange
        case .error: .red
        case .disconnected: .gray
        }
    }
}

struct ConsoleView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollViewReader { proxy in
            List(model.log) { event in
                Text("\(event.direction.rawValue.uppercased()) [\(event.kind.rawValue)] \(event.message)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(event.kind == .error ? Color.red : event.direction == .tx ? Color.blue : Color.primary)
                    .id(event.id)
            }
            .onChange(of: model.log.count) { if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
        }
    }
}
