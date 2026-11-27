import AppKit
import ServiceManagement
import Speech
import SwiftUI
import WyomingKit

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var portDraft = AppSettings.defaultPort
    @State private var addressDraft = ""

    var body: some View {
        let settings = model.settings
        TabView {
            Tab("Language", systemImage: "globe") {
                Form {
                    languageSection
                }
                .formStyle(.grouped)
                .frame(width: 560, height: 380)
            }
            Tab("Wyoming Server", systemImage: "network") {
                Form {
                    serverSection(settings: settings)
                }
                .formStyle(.grouped)
                .frame(width: 560, height: 500)
            }
            Tab("EchoMuse Controller", systemImage: "waveform") {
                EchoMuseSettingsView()
                    .frame(width: 560, height: 560)
            }
            Tab("Launch & Logs", systemImage: "gearshape") {
                Form {
                    launchSection(settings: settings)
                    loggingSection(settings: settings)
                    privacySection
                }
                .formStyle(.grouped)
                .frame(width: 560, height: 460)
            }
        }
        .onAppear {
            portDraft = model.settings.port
            addressDraft = model.settings.allowedAddress
            model.loginItem.refresh()
            model.refreshAddresses()
        }
        .task { await model.reloadCatalog() }
    }

    // MARK: Language and voice

    private var languageSection: some View {
        Section {
            Picker("Language (STT and TTS)", selection: Binding(
                get: { model.settings.languageID },
                set: { id in Task { await model.selectLanguage(id) } }
            )) {
                if model.languages.isEmpty || !model.languages.contains(where: { $0.id == model.settings.languageID }) {
                    Text(model.settings.languageID.isEmpty ? "—" : model.settings.languageID).tag(model.settings.languageID)
                }
                ForEach(model.languages) { option in
                    Text(languageLabel(option)).tag(option.id)
                }
            }

            LabeledContent("Speech model") {
                modelStatusView
            }

            if model.voices.isEmpty {
                Text("No voice is installed for this language.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Picker("Voice", selection: Binding(
                    get: { model.settings.voiceID },
                    set: { model.selectVoice($0) }
                )) {
                    if model.selectedVoiceMissing {
                        Text("Unavailable voice (\(model.settings.voiceID))").tag(model.settings.voiceID)
                    }
                    ForEach(model.voices) { voice in
                        Text(voice.label).tag(voice.id)
                    }
                }
                if model.selectedVoiceMissing {
                    Label("The saved voice is no longer installed. The system default voice for this language is used until you choose another one.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }

            HStack {
                Button {
                    Task { await model.demoSelectedVoice() }
                } label: {
                    Label(model.isPreviewing ? "Playing…" : "Play Sample", systemImage: "play.fill")
                }
                .disabled(model.isPreviewing || model.voices.isEmpty)
                .help("Says: \"\(VoiceCatalog.demoPhrase(for: model.settings.languageID))\"")
                Spacer()
                Button {
                    VoiceCatalog.openVoiceSettings()
                } label: {
                    Label("Get Better Voices…", systemImage: "arrow.down.circle")
                }
                .help("Opens System Settings > Accessibility > Spoken Content. Click the ⓘ button next to System Voice to download voices.")
            }
            Text("For a more natural sound, download an Enhanced or Premium voice: click Get Better Voices…, then the ⓘ button next to System Voice. Choose your language and click the download button next to a voice. It appears here automatically once downloaded.")
                .font(.caption)
                .foregroundStyle(.secondary)

        } header: {
            Text("Language and Voice")
        } footer: {
            Text("A single language is announced to Home Assistant for both speech-to-text and text-to-speech. After changing it, reload the Wyoming integration in Home Assistant.")
        }
    }

    @ViewBuilder
    private var modelStatusView: some View {
        switch model.modelStatus {
        case .unknown:
            ProgressView().controlSize(.small)
        case .installed:
            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .notInstalled:
            Button("Install Model") { Task { await model.installSpeechModel() } }
        case .downloading(let fraction):
            ProgressView(value: fraction) { Text("Downloading…") }
                .frame(width: 180)
        case .unsupported:
            Text("Language not supported").foregroundStyle(.orange)
        case .unavailable:
            Text("Unavailable on this Mac").foregroundStyle(.orange)
        case .failed(let message):
            VStack(alignment: .trailing) {
                Text(message).foregroundStyle(.red).font(.caption)
                Button("Retry") { Task { await model.installSpeechModel() } }
            }
        }
    }

    private func languageLabel(_ option: LanguageOption) -> String {
        var suffix = ""
        if !option.sttSupported {
            suffix = " — TTS only"
        } else if !option.sttInstalled {
            suffix = " — model to download"
        }
        return option.displayName + suffix
    }

    // MARK: Server

    private func serverSection(settings: AppSettings) -> some View {
        Section {
            LabeledContent("Status") {
                Text(serverStateText)
                    .foregroundStyle(model.serverState.isRunning ? .green : .secondary)
            }
            if case .failed(let message) = model.serverState {
                Text(message).foregroundStyle(.red).font(.callout)
            }
            HStack {
                TextField("TCP port", value: $portDraft, format: .number.grouping(.never))
                    .frame(maxWidth: 220)
                Button("Apply") {
                    guard (1024...65535).contains(portDraft) else { return }
                    model.settings.port = portDraft
                    Task { await model.applyNetworkSettings() }
                }
                .disabled(portDraft == model.settings.port || !(1024...65535).contains(portDraft))
            }
            if !(1024...65535).contains(portDraft) {
                Text("Choose a port between 1024 and 65535.").font(.caption).foregroundStyle(.red)
            }

            LabeledContent("Address for Home Assistant") {
                VStack(alignment: .trailing, spacing: 2) {
                    if model.addresses.isEmpty {
                        Text("No active network interface").foregroundStyle(.secondary)
                    }
                    ForEach(model.addresses) { entry in
                        HStack(spacing: 6) {
                            Text("Host \(entry.address) · Port \(String(model.settings.port))")
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.address, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy the \(entry.interface) address")
                        }
                    }
                }
            }

            Toggle("Only accept Home Assistant's IP address", isOn: Binding(
                get: { settings.restrictToAddress },
                set: { settings.restrictToAddress = $0; Task { await model.applyNetworkSettings() } }
            ))
            if settings.restrictToAddress {
                HStack {
                    TextField("e.g. 192.168.1.50", text: $addressDraft)
                    Button("Apply") {
                        settings.allowedAddress = addressDraft.trimmingCharacters(in: .whitespaces)
                        Task { await model.applyNetworkSettings() }
                    }
                    .disabled(NetworkAddressPolicy.parse(addressDraft) == nil || addressDraft == settings.allowedAddress)
                }
            }

            HStack {
                if model.serverState.isRunning {
                    Button("Stop Server") { Task { await model.stopServer() } }
                } else {
                    Button("Start Server") { Task { await model.startServer() } }
                        .disabled(model.serverState == .starting)
                }
            }
        } header: {
            Text("Wyoming Server")
        } footer: {
            Text("Without a restriction, only local network addresses (private, link-local, loopback) are accepted. Never forward this port on your Internet router: Wyoming is neither encrypted nor authenticated.")
        }
    }

    private var serverStateText: String {
        switch model.serverState {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running(let port): return "Running on port \(String(port)) · \(model.connectionCount) session(s)"
        case .failed: return "Error"
        }
    }

    // MARK: Launch

    private func launchSection(settings: AppSettings) -> some View {
        Section("Launch") {
            Toggle("Open at login", isOn: Binding(
                get: { model.loginItem.isRequested },
                set: { model.loginItem.setEnabled($0) }
            ))
            LabeledContent("System status") {
                Text(model.loginItem.statusDescription).foregroundStyle(.secondary)
            }
            if let error = model.loginItem.errorMessage {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            if model.loginItem.status == .requiresApproval {
                Button("Open System Settings > Login Items") { model.loginItem.openSystemSettings() }
            }
            Toggle("Start the server when the app opens", isOn: Binding(
                get: { settings.startServerOnLaunch },
                set: { settings.startServerOnLaunch = $0 }
            ))
        }
    }

    // MARK: Logging

    private func loggingSection(settings: AppSettings) -> some View {
        Section {
            Picker("Log verbosity", selection: Binding(
                get: { settings.logVerbosity },
                set: { settings.logVerbosity = $0 }
            )) {
                ForEach(LogVerbosity.allCases) { level in
                    Text(level.title).tag(level)
                }
            }
        } header: {
            Text("Logging")
        } footer: {
            Text(loggingFooter(settings.logVerbosity))
        }
    }

    private func loggingFooter(_ level: LogVerbosity) -> String {
        switch level {
        case .errors:
            return "Only warnings and errors are recorded."
        case .standard:
            return "Activity is recorded (audio durations, timings), but what is said is replaced by its length."
        case .verbose:
            return "Transcripts and spoken replies appear in the Logs window. They stay in memory only and are erased when the app quits."
        }
    }

    private var privacySection: some View {
        Section("Privacy") {
            Text("Wyoming speech processing happens on this Mac. The optional EchoMuse Controller sends Echo Dot voice requests to your configured Home Assistant server and relays its replies. The app sends no telemetry.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}
