import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EchoMuseSettingsView: View {
    private enum ImportKind { case certificate, privateKey, pkcs12 }

    @Environment(AppModel.self) private var model
    @State private var port = AppSettings.defaultEchoMusePort
    @State private var transport: EchoMuseTransport = .tls
    @State private var credentials = EchoMuseCredentials()
    @State private var importing = false
    @State private var importKind: ImportKind = .certificate
    @State private var feedback: String?
    @State private var saveFailed = false
    @State private var loaded = false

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
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes) { result in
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
        default: return [.item]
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
