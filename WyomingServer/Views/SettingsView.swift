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
            recognitionPickers

            LabeledContent("Speech model") {
                modelStatusView
            }

            if model.voices.isEmpty {
                Text("No usable macOS voice is installed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                replyVoicePickers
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
                .help("Says: \"\(VoiceCatalog.demoPhrase(for: model.voicePreviewLanguage))\"")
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
            Text("Home Assistant can keep its regional code when it uses the same base language for recognition. Choose Server default in Home Assistant to use the reply voice selected here.")
        }
    }

    private var recognitionPickers: some View {
        let selectedID = model.settings.languageID
        let selectedLanguage = LanguageOption.languageCode(for: selectedID)
        let groups = Dictionary(grouping: model.languages, by: \.languageCode)
        let languages = sortedLanguageCodes(groups.keys)
        let variants = (groups[selectedLanguage] ?? []).sorted {
            $0.variantName.localizedStandardCompare($1.variantName) == .orderedAscending
        }

        return pairedPickers("Speech recognition") {
            Picker("Speech recognition language", selection: Binding(
                get: { LanguageOption.languageCode(for: model.settings.languageID) },
                set: { language in
                    guard let options = groups[language] else { return }
                    let installed = options.filter(\.sttInstalled)
                    guard let id = VoiceCatalog.preferredDefault(in: installed.isEmpty ? options : installed) else { return }
                    Task { await model.selectLanguage(id) }
                }
            )) {
                if groups[selectedLanguage] == nil {
                    Text(languageName(selectedLanguage)).tag(selectedLanguage)
                }
                ForEach(languages, id: \.self) { language in
                    Text(languageName(language)).tag(language)
                }
            }
            .disabled(languages.isEmpty)
        } variant: {
            Picker("Country or accent", selection: Binding(
                get: { model.settings.languageID },
                set: { id in Task { await model.selectLanguage(id) } }
            )) {
                if !variants.contains(where: { $0.id == selectedID }) {
                    Text(selectedID.isEmpty ? "—" : selectedID).tag(selectedID)
                }
                ForEach(variants) { option in
                    Text(variantLabel(option)).tag(option.id)
                }
            }
            .disabled(variants.isEmpty)
        }
    }

    private var replyVoicePickers: some View {
        let selectedID = model.settings.voiceID
        let groups = Dictionary(grouping: model.voices, by: \.languageCode)
        let languages = sortedLanguageCodes(groups.keys)
        let recognitionLanguage = LanguageOption.languageCode(for: model.settings.languageID)
        let selectedLanguage = model.voices.first { $0.id == selectedID }?.languageCode
            ?? (groups[recognitionLanguage] == nil ? "" : recognitionLanguage)
        let voices = groups[selectedLanguage] ?? []

        return pairedPickers("Reply voice") {
            Picker("Reply language", selection: Binding(
                get: { selectedLanguage },
                set: { language in
                    guard language != selectedLanguage, let voice = groups[language]?.first else { return }
                    model.selectVoice(voice.id)
                }
            )) {
                if groups[selectedLanguage] == nil {
                    Text(languageName(selectedLanguage)).tag(selectedLanguage)
                }
                ForEach(languages, id: \.self) { language in
                    Text(languageName(language)).tag(language)
                }
            }
        } variant: {
            Picker("Voice", selection: Binding(
                get: { model.settings.voiceID },
                set: { model.selectVoice($0) }
            )) {
                if !voices.contains(where: { $0.id == selectedID }) {
                    Text(selectedID.isEmpty ? "—" : String(localized: "Unavailable voice")).tag(selectedID)
                }
                ForEach(voices) { voice in
                    Text(voice.pickerLabel).tag(voice.id)
                }
            }
            .disabled(voices.isEmpty)
        }
    }

    private func pairedPickers<Language: View, Variant: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder language: () -> Language,
        @ViewBuilder variant: () -> Variant
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                language().frame(width: 125)
                variant().frame(width: 210)
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    private func sortedLanguageCodes(_ codes: some Sequence<String>) -> [String] {
        codes.sorted {
            languageName($0).localizedStandardCompare(languageName($1)) == .orderedAscending
        }
    }

    private func languageName(_ code: String) -> String {
        code.isEmpty ? "—" : (Locale.current.localizedString(forLanguageCode: code) ?? code)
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

    private func variantLabel(_ option: LanguageOption) -> String {
        var suffix = ""
        if !option.sttSupported {
            suffix = " — recognition unavailable"
        } else if !option.sttInstalled {
            suffix = " — model to download"
        }
        return option.variantName + suffix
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
