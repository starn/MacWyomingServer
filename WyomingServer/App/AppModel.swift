import AppKit
import AVFoundation
import Foundation
import Observation
import Speech
import SwiftUI
import UniformTypeIdentifiers
import WyomingKit

/// Main model: settings, server state, languages/voices, local tests and activity log.
@MainActor
@Observable
final class AppModel {
    enum ServerState: Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    enum ModelStatus: Equatable {
        case unknown
        case unavailable  // SpeechTranscriber unavailable on this Mac
        case unsupported  // language not supported by SpeechTranscriber
        case notInstalled
        case downloading(Double)
        case installed
        case failed(String)
    }

    // MARK: Observable state

    struct EchoMuseDevice: Identifiable {
        let id: String
        let port: Int?
        let address: String?
    }

    let settings = AppSettings()
    let loginItem = LoginItemController()
    let logs = LogStore()
    let schedules: ScheduleEngine
    @ObservationIgnored private let scheduleDelivery: ScheduleDelivery
    @ObservationIgnored private let scheduleVoice: ScheduleVoice
    private(set) var scheduleConnectedDots: Set<String> = []

    private(set) var serverState: ServerState = .stopped
    private(set) var echoMuseState: ServerState = .stopped
    private(set) var connectionCount = 0
    private(set) var languages: [LanguageOption] = []
    private(set) var voices: [VoiceOption] = []
    private(set) var modelStatus: ModelStatus = .unknown
    /// The saved voice was removed from the system (deleted in System Settings).
    private(set) var selectedVoiceMissing = false
    private(set) var addresses: [LocalAddresses.Entry] = []
    private var echoMuseDeviceIDs: [String] = []
    private var echoMuseDevicePorts: [String: Int] = [:]
    private var echoMuseDotAddresses: [String: String] = [:]
    private var echoMuseSetupIDs = Set<String>()
    private(set) var echoMuseWakeUploadReady = Set<String>()
    private(set) var isUploadingEchoMuseWakeModel = false
    /// Per-Dot wake word model install started from the menu bar diagram, and its last error.
    private(set) var echoMuseWakeUploadTarget: String?
    private(set) var echoMuseWakeUploadErrors: [String: String] = [:]
    /// Echo Dot whose voice turn is in progress and its stage (Info diagram).
    private(set) var echoMuseActiveDot: String?
    private(set) var echoMuseTurnPhase: EchoMuseTurnPhase = .idle

    /// What the Wyoming server is doing right now (Info diagram).
    enum WyomingActivity: Equatable {
        case idle, receivingAudio, transcribing, synthesizing
    }

    private(set) var wyomingActivity: WyomingActivity = .idle
    /// Address of the last Wyoming client, usually Home Assistant (menu bar diagram).
    private(set) var wyomingClientAddress: String?
    @ObservationIgnored private var wyomingIdleTask: Task<Void, Never>?

    var echoMuseDevices: [EchoMuseDevice] {
        echoMuseDeviceIDs.map {
            EchoMuseDevice(id: $0, port: echoMuseDevicePorts[$0], address: echoMuseDotAddresses[$0])
        }
    }

    var echoMuseSetupDevices: [EchoMuseDevice] {
        echoMuseDevices.filter { echoMuseSetupIDs.contains($0.id) }
    }

    // Local tests
    private(set) var previewStatus: String?
    private(set) var isPreviewing = false

    // End-to-end test (microphone → Wyoming → STT → TTS)
    enum EndToEndPhase: Equatable {
        case idle, recording, sending, speaking
    }

    private(set) var e2ePhase: EndToEndPhase = .idle
    private(set) var recordingDuration: TimeInterval = 0
    private(set) var recordingLevel: Float = 0
    private(set) var e2eSTTStatus: String?
    private(set) var e2eTTSStatus: String?
    /// Transcript returned over Wyoming; editable, and spoken back over Wyoming.
    var e2eText = ""
    var e2eAutoSpeak = true

    // MARK: Components

    @ObservationIgnored let serviceState: VoiceServiceState
    @ObservationIgnored private var server: WyomingServer?
    @ObservationIgnored private var echoMuse: EchoMuseController?
    @ObservationIgnored private var echoMuseSetupPanel: NSPanel?
    @ObservationIgnored private var unresolvedEchoDotIDs = Set<String>()
    @ObservationIgnored private var previewPlayer: AVAudioPlayer?
    @ObservationIgnored private var didBootstrap = false
    @ObservationIgnored private var voicesObserver: NSObjectProtocol?
    @ObservationIgnored private var recorder: MicrophoneRecorder?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var e2ePlayer: AVAudioPlayer?

    /// Name announced to Home Assistant ("<name> STT" / "<name> TTS").
    static let appName = "Wyoming Server"
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    init() {
        let engine = ScheduleEngine(store: .application)
        schedules = engine
        scheduleDelivery = ScheduleDelivery(engine: engine)
        scheduleVoice = ScheduleVoice(engine: engine)
        serviceState = VoiceServiceState(appName: Self.appName, appVersion: Self.appVersion)
        voicesObserver = NotificationCenter.default.addObserver(
            forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.logInfo("System voices changed")
                await self?.reloadCatalog()
            }
        }
    }

    /// Called once at launch.
    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        logInfo("App started (version \(Self.appVersion))")
        refreshAddresses()
        scheduleDelivery.availableDots = { [weak self] in self?.echoMuse?.scheduleReadyDots ?? [] }
        scheduleDelivery.setRinging = { [weak self] id, ringing in
            self?.echoMuse?.setScheduleRinging(ringing, on: id)
        }
        scheduleDelivery.play = { [weak self] item, announce in
            await self?.echoMuse?.playSchedule(item, announce: announce) ?? false
        }
        scheduleDelivery.report = { [weak self] message in self?.logs.error("Timers & Alarms · " + message) }
        if let message = schedules.storageError { logs.error("Timers & Alarms · " + message) }
        scheduleDelivery.start()
        await reloadCatalog()
        if settings.startServerOnLaunch {
            await startServer()
        } else if settings.echoMuseEnabled {
            do {
                try refreshEchoMuseDevices(EchoMuseCredentials.load())
            } catch {
                logEchoMuse(.warning, error.localizedDescription)
            }
        }
    }

    // MARK: Logging

    func logInfo(_ message: String) {
        logs.info(message, verbosity: settings.logVerbosity)
    }

    private func record(_ event: WyomingLogEvent) {
        if case .clientConnected(let address) = event { wyomingClientAddress = address }
        updateWyomingActivity(for: event)
        logs.record(event, verbosity: settings.logVerbosity)
    }

    /// Short steps (a 0.1 s transcription) stay visible for a moment in the Info diagram.
    private func updateWyomingActivity(for event: WyomingLogEvent) {
        let next: WyomingActivity
        switch event {
        case .transcriptionStarted: next = .receivingAudio
        case .audioReceived: next = .transcribing
        case .synthesisRequested: next = .synthesizing
        case .transcriptSent, .audioSent, .errorSent, .protocolError, .clientDisconnected: next = .idle
        default: return
        }
        wyomingIdleTask?.cancel()
        guard next == .idle else {
            wyomingActivity = next
            return
        }
        wyomingIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.wyomingActivity = .idle
        }
    }

    // MARK: Languages and voices

    func reloadCatalog() async {
        languages = await VoiceCatalog.availableLanguages()
        if settings.languageID.isEmpty, let preferred = VoiceCatalog.preferredDefault(in: languages) {
            settings.languageID = preferred
        }
        refreshVoices()
        await refreshModelStatus()
    }

    func selectLanguage(_ id: String) async {
        guard id != settings.languageID else { return }
        settings.languageID = id
        modelStatus = .unknown
        logInfo("Language set to \(id)")
        refreshVoices()
        await refreshModelStatus()
    }

    func selectVoice(_ id: String) {
        settings.voiceID = id
        if let voice = voices.first(where: { $0.id == id }) {
            logInfo("Voice set to \(voice.name) (\(voice.quality))")
        }
        refreshVoices()
    }

    private func refreshVoices() {
        voices = VoiceCatalog.voices(preferredLanguage: settings.languageID)
        if settings.voiceID.isEmpty, let first = voices.first {
            let matching = voices.first { ServiceDescription.primaryLanguageMatches($0.language, settings.languageID) }
            settings.voiceID = (matching ?? first).id
        }
        let missing = !settings.voiceID.isEmpty && !voices.contains(where: { $0.id == settings.voiceID })
        if missing && !selectedVoiceMissing {
            logs.warning("The selected voice is no longer installed; the default voice for \(settings.languageID) will be used")
        }
        selectedVoiceMissing = missing
        publishServiceState()
    }

    func refreshModelStatus() async {
        let language = settings.languageID
        guard !language.isEmpty else {
            modelStatus = .unknown
            publishServiceState()
            return
        }
        if case .downloading = modelStatus { return }
        guard await SpeechTranscriber.isAvailable else {
            modelStatus = .unavailable
            publishServiceState()
            return
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            modelStatus = .unsupported
            publishServiceState()
            return
        }
        let installed = await SpeechTranscriber.installedLocales
        guard settings.languageID == language else { return }
        modelStatus = installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) ? .installed : .notInstalled
        publishServiceState()
    }

    /// Downloads and installs the speech model through AssetInventory (managed by macOS).
    func installSpeechModel() async {
        let language = settings.languageID
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            modelStatus = .unsupported
            return
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
                // Nothing to download: the model is already present.
                await refreshModelStatus()
                return
            }
            logInfo("Downloading speech model for \(language)…")
            modelStatus = .downloading(0)
            let progress = request.progress
            let poller = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    self?.modelStatus = .downloading(progress.fractionCompleted)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            defer { poller.cancel() }
            try await request.downloadAndInstall()
            poller.cancel()
            modelStatus = .unknown
            logInfo("Speech model for \(language) installed")
            await reloadCatalog()
        } catch {
            modelStatus = .failed(error.localizedDescription)
            logs.error("Speech model installation failed: \(error.localizedDescription)")
        }
    }

    /// Copies settings into the state read by the server (`info`, voice choice).
    private func publishServiceState() {
        serviceState.update(
            language: settings.languageID.isEmpty ? "en-US" : settings.languageID,
            sttInstalled: modelStatus == .installed,
            voices: voices,
            selectedVoiceID: settings.voiceID.isEmpty ? nil : settings.voiceID)
    }

    // MARK: Server

    func refreshAddresses() {
        addresses = LocalAddresses.current()
    }

    func startServer() async {
        switch serverState {
        case .running, .starting: return
        default: break
        }
        serverState = .starting
        refreshAddresses()
        publishServiceState()

        var policy = NetworkAddressPolicy()
        if settings.restrictToAddress {
            let address = settings.allowedAddress.trimmingCharacters(in: .whitespaces)
            guard NetworkAddressPolicy.parse(address) != nil else {
                let message = "Invalid allowed address: \"\(address)\"."
                serverState = .failed(message)
                logs.error(message)
                return
            }
            policy = NetworkAddressPolicy(mode: .allowList, allowedAddresses: [address])
        }

        let configuration = WyomingServer.Configuration(port: UInt16(settings.port), addressPolicy: policy)
        let newServer = WyomingServer(
            configuration: configuration,
            stt: AppleSpeechToTextEngine(),
            tts: AppleTextToSpeechEngine(state: serviceState),
            describer: serviceState,
            eventHandler: { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            },
            logger: { [weak self] event in
                Task { @MainActor in self?.record(event) }
            })
        do {
            let port = try await newServer.start()
            server = newServer
            serverState = .running(port: port)
            let access = settings.restrictToAddress ? "only \(settings.allowedAddress)" : "local network only"
            logInfo("Server started on port \(port) (\(access))")
            startEchoMuseIfEnabled()
        } catch {
            server = nil
            serverState = .failed(error.localizedDescription)
            logs.error("Server could not start: \(error.localizedDescription)")
        }
    }

    func stopServer() async {
        stopEchoMuse()
        guard let current = server else {
            if case .failed = serverState { serverState = .stopped }
            return
        }
        server = nil
        await current.stop()
        connectionCount = 0
        wyomingIdleTask?.cancel()
        wyomingActivity = .idle
        serverState = .stopped
        logInfo("Server stopped")
    }

    /// Applies a new port or access rule (restarts the server if needed).
    func applyNetworkSettings() async {
        guard serverState.isRunning else {
            if case .failed = serverState { serverState = .stopped }
            return
        }
        await stopServer()
        await startServer()
    }

    private func handle(_ event: WyomingServer.Event) {
        switch event {
        case .connectionCountChanged(let count):
            connectionCount = count
        case .failed(let error):
            stopEchoMuse()
            server = nil
            connectionCount = 0
            serverState = .failed(error.localizedDescription)
            logs.error("Server stopped unexpectedly: \(error.localizedDescription)")
        }
    }

    // MARK: EchoMuse Controller

    func setEchoMuseEnabled(_ enabled: Bool) {
        settings.echoMuseEnabled = enabled
        if enabled { startEchoMuseIfEnabled() }
        else { stopEchoMuse() }
    }

    func refreshEchoMuseDevices(_ credentials: EchoMuseCredentials) throws {
        let devices = try credentials.devices(for: credentials.selectedTransport)
        echoMuseDeviceIDs = devices.keys.filter { !credentials.bannedIDs.contains($0) }.sorted()
        echoMuseDevicePorts = credentials.satellitePorts ?? [:]
    }

    func setEchoMuseDotParameters(_ parameters: EchoMuseDotParameters, colors: EchoMuseRingColors) {
        settings.echoMuseDotParameters = parameters
        settings.echoMuseRingColors = colors
        echoMuse?.updateDotParameters(parameters, colors: colors)
    }

    func uploadEchoMuseWakeModel(from url: URL, to ids: [String]) async throws -> [String: String] {
        guard let controller = echoMuse, ids.contains(where: echoMuseWakeUploadReady.contains),
              !isUploadingEchoMuseWakeModel else {
            throw EchoMuseFailure("Model upload requires an available Echo Dot and no other upload in progress.")
        }
        isUploadingEchoMuseWakeModel = true
        defer { isUploadingEchoMuseWakeModel = false }
        let data = try await Task.detached(priority: .userInitiated) { try EchoMuseWakeModel.read(url) }.value
        var failures: [String: String] = [:]
        for id in ids {
            guard echoMuse === controller, echoMuseWakeUploadReady.contains(id) else {
                failures[id] = "The Dot was unavailable for model upload."
                continue
            }
            do {
                let model = try await controller.uploadWakeModel(data, fileName: url.lastPathComponent, to: id)
                settings.echoMuseWakeModels[id] = model
            } catch {
                failures[id] = error.localizedDescription
            }
        }
        return failures
    }

    func removeEchoMuseDevice(_ id: String) throws {
        var credentials = try EchoMuseCredentials.load()
        for mode in EchoMuseTransport.allCases {
            var devices = try credentials.devices(for: mode)
            if devices.removeValue(forKey: id) != nil {
                credentials.setDevices(devices, for: mode)
            }
        }
        // Preserve the ESPHome port so a later registration can reuse Home Assistant's entry.
        try applyLiveEchoMusePolicy(credentials)
        echoMuseDotAddresses.removeValue(forKey: id)
        echoMuseSetupIDs.remove(id)
        if echoMuseSetupIDs.isEmpty { closeEchoMuseSetup() }
        logEchoMuse(.info, "Removed Echo Dot \(id)")
    }

    /// Remove action of the menu bar diagram; a failure is reported in the log.
    func removeEchoMuseDot(_ id: String) {
        do {
            try removeEchoMuseDevice(id)
        } catch {
            logEchoMuse(.error, "Could not remove Echo Dot \(id): \(error.localizedDescription)")
        }
    }

    /// Chooses an OpenWakeWord .onnx model and installs it on one Dot. The open panel and the
    /// upload live here, not in the menu bar panel, which closes when the open panel appears.
    func chooseEchoMuseWakeModel(for id: String) {
        Task {
            let panel = NSOpenPanel()
            panel.title = "Import Wake Word Model"
            panel.allowedContentTypes = [UTType(filenameExtension: "onnx") ?? .data]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            NSApp.activate()
            guard await panel.begin() == .OK, let url = panel.url else { return }
            echoMuseWakeUploadErrors[id] = nil
            echoMuseWakeUploadTarget = id
            defer { echoMuseWakeUploadTarget = nil }
            do {
                echoMuseWakeUploadErrors[id] = try await uploadEchoMuseWakeModel(from: url, to: [id])[id]
            } catch {
                echoMuseWakeUploadErrors[id] = error.localizedDescription
            }
        }
    }

    func showEchoMuseSetup(for id: String) {
        guard echoMuseDeviceIDs.contains(id), echoMuseDevicePorts[id] != nil else { return }
        refreshAddresses()
        echoMuseSetupIDs.insert(id)
        if echoMuseSetupPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 510, height: 340),
                                styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
            panel.title = "Home Assistant Setup"
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.contentViewController = NSHostingController(rootView: EchoMuseSetupView().environment(self))
            panel.center()
            echoMuseSetupPanel = panel
        }
        guard let panel = echoMuseSetupPanel else { return }
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let panel, self?.echoMuseSetupPanel === panel else { return }
            WindowPresentation.bringForward(panel)
        }
    }

    func closeEchoMuseSetup() {
        echoMuseSetupPanel?.orderOut(nil)
        echoMuseSetupPanel = nil
        echoMuseSetupIDs.removeAll()
    }

    func applyEchoMuseSettings(port: Int, credentials: EchoMuseCredentials) throws -> EchoMuseCredentials {
        guard (1024...65535).contains(port), port != settings.port else {
            throw EchoMuseFailure("Choose an EchoMuse port from 1024 to 65535 that differs from the Wyoming port.")
        }
        var updated = try EchoMuseCredentials.load()
        updated.transport = credentials.transport
        updated.serverCertificatePEM = credentials.serverCertificatePEM
        updated.serverPrivateKeyPEM = credentials.serverPrivateKeyPEM
        updated.identityData = credentials.identityData
        updated.identityPassword = credentials.identityPassword
        let devices = try updated.devices(for: updated.selectedTransport)
        let reserved: Set<Int> = [port, settings.port]
        try updated.prepareSatellites(devices: devices, excluding: reserved)
        _ = try updated.satellites(devices: devices, excluding: reserved)
        if updated.selectedTransport == .tls, updated.hasPEMSelection || updated.identityData != nil {
            _ = try updated.tlsIdentity()
            if updated.hasPEMSelection {
                updated.identityData = nil
                updated.identityPassword = ""
            }
        }
        try updated.save()
        settings.echoMusePort = port
        stopEchoMuse()
        try refreshEchoMuseDevices(updated)
        startEchoMuseIfEnabled()
        return updated
    }

    private func startEchoMuseIfEnabled() {
        guard settings.echoMuseEnabled, serverState.isRunning, echoMuse == nil else { return }
        echoMuseState = .starting
        do {
            var credentials = try EchoMuseCredentials.load()
            let mode = credentials.selectedTransport
            let devices = try credentials.devices(for: mode).filter { !credentials.bannedIDs.contains($0.key) }
            guard let port = UInt16(exactly: settings.echoMusePort), port != runningPort else {
                throw EchoMuseFailure("The EchoMuse port must differ from the Wyoming port.")
            }
            let link: EchoMuseConfiguration.Link
            switch mode {
            case .tls:
                link = .tls(try credentials.tlsIdentity(), tokens: devices)
            case .plain:
                link = .plain(addresses: devices)
            }
            let reserved: Set<Int> = [Int(port), settings.port]
            if !devices.isEmpty, credentials.espHomeSeed == nil || devices.keys.contains(where: { credentials.satellitePorts?[$0] == nil }) {
                try credentials.prepareSatellites(devices: devices, excluding: reserved)
                try credentials.save()
            }
            let configuration = EchoMuseConfiguration(
                port: port,
                link: link,
                satellites: try credentials.satellites(devices: devices, excluding: reserved),
                bannedIDs: credentials.bannedIDs,
                ringColors: settings.echoMuseRingColors,
                wakeModels: settings.echoMuseWakeModels,
                dotParameters: settings.echoMuseDotParameters)
            let controller = try EchoMuseController(configuration: configuration, scheduleVoice: scheduleVoice,
                                                    speechState: serviceState, log: { [weak self] level, message in
                self?.logEchoMuse(level, message)
            }, state: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let port):
                    self.echoMuseState = .running(port: port)
                    self.logEchoMuse(.info, "Controller listening on port \(port) (\(mode.title))")
                case .failure(let error): self.echoMuseFailed(error)
                }
            })
            controller.onDiscovery = { [weak self] dot, token in
                self?.handleEchoDiscovery(dot, token: token, mode: mode) ?? .pending
            }
            controller.onRegistered = { [weak self] dot, newlyApproved in
                guard let self else { return }
                self.echoMuseDotAddresses[dot.id] = dot.address
                if newlyApproved { self.showEchoMuseSetup(for: dot.id) }
            }
            controller.onTurnPhase = { [weak self] id, phase in
                self?.echoMuseActiveDot = id
                self?.echoMuseTurnPhase = phase
            }
            controller.onWakeUploadAvailability = { [weak self] id, ready in
                if ready { self?.echoMuseWakeUploadReady.insert(id) }
                else { self?.echoMuseWakeUploadReady.remove(id) }
            }
            controller.onAudioAvailability = { [weak self] id, ready in
                guard let self else { return }
                if ready {
                    if self.scheduleConnectedDots.insert(id).inserted, self.schedules.active(on: id) != nil {
                        self.logEchoMuse(.info, "\(id) audio reconnected with a ringing occurrence")
                    }
                } else {
                    self.scheduleConnectedDots.remove(id)
                }
                self.scheduleDelivery.refresh()
            }
            controller.onScheduleStopRequested = { [weak self] id in
                guard let self, let ringing = self.schedules.active(on: id) else { return false }
                try self.schedules.dismiss(ringing.id)
                return true
            }
            try refreshEchoMuseDevices(credentials)
            echoMuse = controller
            controller.start()
        } catch {
            echoMuseFailed(error)
        }
    }

    private func handleEchoDiscovery(_ dot: DiscoveredEchoDot, token: String?,
                                     mode: EchoMuseTransport) -> EchoMuseController.DiscoveryDecision {
        do {
            var updated = try EchoMuseCredentials.load()
            var devices = try updated.devices(for: mode)
            guard !updated.bannedIDs.contains(dot.id), devices.count < 32 else { return .refused }
            guard let value = mode == .tls ? token : EchoMuseConfiguration.localIPv4(dot.address),
                  let validated = try? EchoMuseConfiguration.devices(from: "\(dot.id) \(value)", transport: mode)[dot.id],
                  devices[dot.id] == nil, !devices.values.contains(validated) else {
                if unresolvedEchoDotIDs.count < 24, unresolvedEchoDotIDs.insert(dot.id).inserted {
                    logEchoMuse(.warning, "Echo Dot \(dot.id) at \(dot.address) could not be added. Check its existing pairing or local address.")
                }
                return .pending
            }
            devices[dot.id] = validated
            updated.setDevices(devices, for: mode)
            try applyLiveEchoMusePolicy(updated)
            unresolvedEchoDotIDs.remove(dot.id)
            logEchoMuse(.info, "Automatically added Echo Dot \(dot.id) at \(dot.address)")
            return .approved
        } catch {
            logEchoMuse(.warning, "Could not add Echo Dot \(dot.id): \(error.localizedDescription)")
            return .pending
        }
    }

    private func applyLiveEchoMusePolicy(_ credentials: EchoMuseCredentials) throws {
        var updated = credentials
        let mode = updated.selectedTransport
        let devices = try updated.devices(for: mode).filter { !updated.bannedIDs.contains($0.key) }
        let reserved: Set<Int> = [settings.echoMusePort, settings.port]
        if !devices.isEmpty { try updated.prepareSatellites(devices: devices, excluding: reserved) }
        if let echoMuse {
            let link: EchoMuseConfiguration.Link
            switch mode {
            case .tls: link = .tls(try updated.tlsIdentity(), tokens: devices)
            case .plain: link = .plain(addresses: devices)
            }
            try echoMuse.updateDevices(link: link, bannedIDs: updated.bannedIDs,
                                       configurations: updated.satellites(devices: devices, excluding: reserved)) {
                try updated.save()
            }
        } else {
            try updated.save()
        }
        try refreshEchoMuseDevices(updated)
    }

    private func echoMuseFailed(_ error: Error) {
        stopEchoMuse()
        echoMuseState = .failed(error.localizedDescription)
        logEchoMuse(.error, "Controller could not start: \(error.localizedDescription)")
    }

    private func stopEchoMuse() {
        unresolvedEchoDotIDs.removeAll()
        closeEchoMuseSetup()
        let wasActive = echoMuse != nil
        echoMuse?.stop()
        echoMuse = nil
        echoMuseWakeUploadReady.removeAll()
        echoMuseActiveDot = nil
        echoMuseTurnPhase = .idle
        scheduleConnectedDots.removeAll()
        echoMuseState = .stopped
        if wasActive { logEchoMuse(.info, "Controller stopped") }
    }

    private func logEchoMuse(_ level: LogEntry.Level, _ message: String) {
        let message = "EchoMuse · " + message
        switch level {
        case .info: logInfo(message)
        case .warning: logs.warning(message)
        case .error: logs.error(message)
        }
    }

    // MARK: End-to-end test over Wyoming

    /// Port of the running server, or `nil`.
    var runningPort: UInt16? {
        if case .running(let port) = serverState { return port }
        return nil
    }

    func startRecording() async {
        guard e2ePhase == .idle else { return }
        e2eTTSStatus = nil
        guard runningPort != nil else {
            e2eSTTStatus = "Start the server first: the test goes through the Wyoming server."
            return
        }
        guard await MicrophoneRecorder.requestPermission() else {
            let message = MicrophoneRecorder.RecorderError.permissionDenied.localizedDescription
            e2eSTTStatus = message
            logs.error("Test: \(message)")
            return
        }
        let recorder = MicrophoneRecorder()
        do {
            try recorder.start()
        } catch {
            e2eSTTStatus = "Could not start recording: \(error.localizedDescription)"
            logs.error("Test: could not start recording: \(error.localizedDescription)")
            return
        }
        self.recorder = recorder
        recordingDuration = 0
        recordingLevel = 0
        e2ePhase = .recording
        e2eSTTStatus = "Recording… speak now, then click the stop button."
        logInfo("Test: microphone recording started")
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let recorder = self.recorder else { return }
                self.recordingDuration = recorder.duration
                self.recordingLevel = recorder.level
                if recorder.duration >= MicrophoneRecorder.maxDuration {
                    // New task: this one is cancelled by stopRecordingAndSend().
                    Task { @MainActor in await self.stopRecordingAndSend() }
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// Stops recording without sending anything (e.g. the Test window was closed).
    func cancelRecording() {
        guard e2ePhase == .recording, let recorder else { return }
        meterTask?.cancel()
        meterTask = nil
        _ = recorder.stop()
        self.recorder = nil
        recordingLevel = 0
        e2ePhase = .idle
        e2eSTTStatus = "Recording cancelled."
        logInfo("Test: recording cancelled")
    }

    /// Stops recording, sends the audio to our own server over Wyoming exactly like
    /// Home Assistant does, and shows the transcript it returns.
    func stopRecordingAndSend() async {
        guard e2ePhase == .recording, let recorder else { return }
        meterTask?.cancel()
        meterTask = nil
        let pcm = recorder.stop()
        self.recorder = nil
        recordingLevel = 0
        let format = MicrophoneRecorder.wyomingFormat
        let seconds = Double(pcm.count) / Double(format.bytesPerSecond)
        logInfo("Test: microphone recording stopped (\(LogStore.seconds(seconds)))")
        guard seconds >= 0.3 else {
            e2ePhase = .idle
            e2eSTTStatus = "Recording too short."
            return
        }
        guard let port = runningPort else {
            e2ePhase = .idle
            e2eSTTStatus = "The server is no longer running."
            return
        }
        e2ePhase = .sending
        e2eSTTStatus = "Sending \(LogStore.seconds(seconds)) of audio over Wyoming to 127.0.0.1:\(port)…"
        let started = Date()
        do {
            let text = try await WyomingClient.transcribe(
                host: "127.0.0.1", port: port, pcm: pcm, format: format,
                language: settings.languageID.isEmpty ? nil : settings.languageID)
            e2eText = text
            let elapsed = LogStore.seconds(Date().timeIntervalSince(started))
            if text.isEmpty {
                e2eSTTStatus = "STT over Wyoming: \(LogStore.seconds(seconds)) of audio, no speech recognized (\(elapsed))."
            } else {
                e2eSTTStatus = "STT over Wyoming: \(LogStore.seconds(seconds)) of audio → \(text.count) characters in \(elapsed)."
                if e2eAutoSpeak {
                    await speakViaWyoming()
                    return
                }
            }
        } catch {
            e2eSTTStatus = "STT over Wyoming failed: \(error.localizedDescription)"
            logs.error("Test: STT over Wyoming failed: \(error.localizedDescription)")
        }
        e2ePhase = .idle
    }

    /// Sends the text area's content to our own server over Wyoming (`synthesize`)
    /// and plays the audio it returns.
    func speakViaWyoming() async {
        let text = e2eText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let port = runningPort else {
            e2eTTSStatus = "Start the server first: the test goes through the Wyoming server."
            return
        }
        e2ePhase = .speaking
        defer { e2ePhase = .idle }
        e2eTTSStatus = "Requesting speech over Wyoming…"
        let started = Date()
        do {
            let (format, pcm) = try await WyomingClient.synthesize(
                host: "127.0.0.1", port: port, text: text,
                voice: settings.voiceID.isEmpty ? nil : settings.voiceID)
            let player = try AVAudioPlayer(data: PCM.wav(pcm: pcm, format: format))
            e2ePlayer = player
            player.play()
            let duration = Double(pcm.count) / Double(format.bytesPerSecond)
            e2eTTSStatus = "TTS over Wyoming: \(LogStore.seconds(duration)) of audio (\(format)) received in \(LogStore.seconds(Date().timeIntervalSince(started)))."
        } catch {
            e2eTTSStatus = "TTS over Wyoming failed: \(error.localizedDescription)"
            logs.error("Test: TTS over Wyoming failed: \(error.localizedDescription)")
        }
    }

    // MARK: Tests without Home Assistant

    /// Synthesizes through the same path as the server (write + conversion), then plays the result.
    func previewVoice(text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isPreviewing = true
        previewStatus = "Synthesizing…"
        defer { isPreviewing = false }
        let engine = AppleTextToSpeechEngine(state: serviceState)
        let started = Date()
        var format: AudioFormat?
        var pcm = Data()
        do {
            for try await output in engine.synthesize(text: trimmed, voice: nil, language: nil) {
                switch output {
                case .format(let f): format = f
                case .audio(let bytes): pcm.append(bytes)
                }
            }
            guard let format else { throw VoiceServiceError(code: "tts-empty", message: "No audio produced") }
            let player = try AVAudioPlayer(data: PCM.wav(pcm: pcm, format: format))
            previewPlayer = player
            player.play()
            let duration = Double(pcm.count) / Double(format.bytesPerSecond)
            previewStatus = "\(LogStore.seconds(duration)) · PCM \(format) — the format announced to Home Assistant"
            logInfo("Test: synthesized \(LogStore.content(trimmed, verbosity: settings.logVerbosity)) → \(LogStore.seconds(duration)) (\(format)) in \(LogStore.seconds(Date().timeIntervalSince(started)))")
        } catch {
            previewStatus = "Failed: \(error.localizedDescription)"
            logs.error("Test: speech synthesis failed: \(error.localizedDescription)")
        }
    }

    var voicePreviewLanguage: String {
        voices.first { $0.id == settings.voiceID }?.language ?? settings.languageID
    }

    /// Speaks a sample sentence in the selected voice's locale.
    func demoSelectedVoice() async {
        await previewVoice(text: VoiceCatalog.demoPhrase(for: voicePreviewLanguage))
    }
}
