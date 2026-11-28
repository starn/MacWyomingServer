import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EchoMuseSettingsView: View {
    private enum ImportKind { case certificate, privateKey, pkcs12, wakeModel(String) }

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var port = AppSettings.defaultEchoMusePort
    @State private var transport: EchoMuseTransport = .tls
    @State private var credentials = EchoMuseCredentials()
    @State private var importing = false
    @State private var importKind: ImportKind = .certificate
    @State private var feedback: String?
    @State private var saveFailed = false
    @State private var loaded = false
    @State private var uploadingDot: String?
    @State private var uploadErrors: [String: String] = [:]

    var body: some View {
        Form {
            Section {
                Toggle("Enable EchoMuse Controller", isOn: Binding(
                    get: { model.settings.echoMuseEnabled }, set: { model.setEchoMuseEnabled($0) }
                ))
                .toggleStyle(.checkbox)
                LabeledContent("Status", value: status)
                if case .failed(let message) = model.echoMuseState {
                    Text(message).foregroundStyle(.red)
                }
            } footer: {
                Text("Echo Dots find this controller via Bonjour and are added automatically.")
            }
            Section {
                Picker("Echo Dot connection", selection: Binding(
                    get: { transport }, set: selectTransport
                )) {
                    ForEach(EchoMuseTransport.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                TextField(transport == .tls ? "TLS port" : "WebSocket port", value: $port, format: .number.grouping(.never))
                if transport == .tls {
                    fileRow("Server certificate", file: "server.pem", imported: credentials.serverCertificatePEM != nil,
                            kind: .certificate)
                    fileRow("Server private key", file: "server.key", imported: credentials.serverPrivateKeyPEM != nil,
                            kind: .privateKey)
                    if !credentials.hasPEMSelection && credentials.identityData != nil {
                        SecureField("PKCS#12 password", text: $credentials.identityPassword)
                    }
                    Button("Import existing PKCS#12…") { selectFile(.pkcs12) }
                }
            } header: {
                Text("Connection")
            }
            Section {
                HStack {
                    Button("Apply Settings", action: apply)
                        .disabled(!loaded)
                    if let feedback {
                        Text(feedback).foregroundStyle(saveFailed ? .red : .secondary)
                    }
                }
            }
            Section {
                Button("All Echo Dots Parameters…") {
                    WindowPresentation.open(.echoMuseParameters) {
                        openWindow(id: WindowPresentation.Scene.echoMuseParameters.rawValue)
                    }
                }
            }
            Section {
                if model.echoMuseDevices.isEmpty {
                    Text("No Echo Dots added yet.").foregroundStyle(.secondary)
                }
                ForEach(model.echoMuseDevices) { device in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(device.id).font(.headline)
                        if let address = device.address {
                            Text("Echo Dot IP: \(address)").foregroundStyle(.secondary)
                        }
                        if let port = device.port {
                            Text("ESPHome port: \(port, format: .number.grouping(.never))").foregroundStyle(.secondary)
                        }
                        if let model = model.settings.echoMuseWakeModels[device.id] {
                            Text("Wake word model: \(model.fileName)").foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Home Assistant Setup…") { model.showEchoMuseSetup(for: device.id) }
                                .disabled(device.port == nil)
                            Button("Remove") { remove(device.id) }
                                .disabled(uploadingDot == device.id)
                        }
                        HStack {
                            Button("Import Wake Word Model…") { selectFile(.wakeModel(device.id)) }
                                .disabled(model.isUploadingEchoMuseWakeModel || !model.echoMuseWakeUploadReady.contains(device.id))
                                .help("Choose an OpenWakeWord .onnx classifier for this Dot. The Dot must be connected and listening locally.")
                            if uploadingDot == device.id {
                                ProgressView().controlSize(.small)
                                Text("Installing model…").foregroundStyle(.secondary)
                            }
                        }
                        if let error = uploadErrors[device.id] {
                            Text(error).foregroundStyle(.red)
                        }
                    }
                }
            } header: {
                Text("Echo Dots")
            } footer: {
                Text("A removed Echo Dot can be added again automatically when it reconnects.")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes) { result in
            if case .wakeModel(let id) = importKind {
                if case .success(let file) = result { uploadModel(file, to: id) }
                return
            }
            do {
                let file = try result.get()
                let hasAccess = file.startAccessingSecurityScopedResource()
                defer { if hasAccess { file.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: 128 * 1024 + 1), !data.isEmpty, data.count <= 128 * 1024 else {
                    throw EchoMuseFailure("Select a nonempty file smaller than 128 KB.")
                }
                switch importKind {
                case .certificate:
                    credentials.serverCertificatePEM = data
                case .privateKey:
                    credentials.serverPrivateKeyPEM = data
                case .pkcs12:
                    credentials.serverCertificatePEM = nil
                    credentials.serverPrivateKeyPEM = nil
                    credentials.identityData = data
                    credentials.identityPassword = ""
                case .wakeModel: break
                }
                feedback = nil
            } catch {
                saveFailed = true
                feedback = (error as? EchoMuseFailure)?.message ?? "Could not read the selected identity."
            }
        }
    }

    private var importTypes: [UTType] {
        switch importKind {
        case .pkcs12: return [.pkcs12]
        case .wakeModel: return [UTType(filenameExtension: "onnx") ?? .data]
        default: return [.item]
        }
    }

    private func uploadModel(_ url: URL, to id: String) {
        uploadErrors[id] = nil
        uploadingDot = id
        Task {
            defer { uploadingDot = nil }
            do {
                uploadErrors[id] = try await model.uploadEchoMuseWakeModel(from: url, to: [id])[id]
            } catch {
                uploadErrors[id] = error.localizedDescription
            }
        }
    }

    private func fileRow(_ title: String, file: String, imported: Bool, kind: ImportKind) -> some View {
        LabeledContent(title) {
            HStack {
                if imported { Text("Selected").foregroundStyle(.secondary) }
                Button("Import \(file)…") { selectFile(kind) }
            }
        }
    }

    private func selectFile(_ kind: ImportKind) {
        importKind = kind
        importing = true
    }

    private var status: String {
        if !model.settings.echoMuseEnabled { return "Disabled" }
        switch model.echoMuseState {
        case .stopped: return "Starts with Wyoming"
        case .starting: return "Starting…"
        case .running(let port): return "Listening on port \(port)"
        case .failed: return "Setup or start failed"
        }
    }

    private func load() {
        guard !loaded else { return }
        port = model.settings.echoMusePort
        do {
            credentials = try EchoMuseCredentials.load()
            try model.refreshEchoMuseDevices(credentials)
            transport = credentials.selectedTransport
            loaded = true
            saveFailed = false
            feedback = nil
        } catch {
            saveFailed = true
            feedback = error.localizedDescription
        }
    }

    private func remove(_ id: String) {
        do {
            try model.removeEchoMuseDevice(id)
            saveFailed = false
            feedback = nil
        } catch {
            saveFailed = true
            feedback = error.localizedDescription
        }
    }

    private func selectTransport(_ mode: EchoMuseTransport) {
        guard mode != transport else { return }
        if port == transport.defaultPort { port = mode.defaultPort }
        transport = mode
        feedback = nil
    }

    private func apply() {
        do {
            var draft = credentials
            draft.transport = transport
            credentials = try model.applyEchoMuseSettings(port: port, credentials: draft)
            saveFailed = false
            feedback = "Settings saved."
        } catch {
            saveFailed = true
            feedback = error.localizedDescription
        }
    }
}
