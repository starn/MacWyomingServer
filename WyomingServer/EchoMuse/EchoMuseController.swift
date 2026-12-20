import AVFoundation
import Foundation
import Network
import Security
import WyomingKit

struct DiscoveredEchoDot: Identifiable, Equatable {
    let id: String
    let address: String
}

/// Stage of the voice turn in progress, reported for the Info diagram.
enum EchoMuseTurnPhase: Equatable {
    case idle, listening, processing, replying
}

@MainActor
final class EchoMuseController: NSObject, @preconcurrency NetServiceDelegate {
    @MainActor
    private final class Dot {
        let control: EchoMuseSocket
        let supportsLEDAnimation: Bool
        let supportsWakeModels: Bool
        var audio: EchoMuseSocket?
        var playback: EchoMusePlayback?
        var media: EchoMuseMediaPlayback?
        var listenState = "unknown"
        var muted = false
        var scheduleRinging = false
        var speakerLevel: Int?
        var lastSession: UInt32?
        var earlySession: UInt32?
        var earlyAudio: [Data] = []
        var earlySince = ContinuousClock.now

        init(control: EchoMuseSocket, capabilities: [String]) {
            self.control = control
            supportsLEDAnimation = capabilities.contains("led_anim")
            supportsWakeModels = capabilities.contains("oww_shadow")
        }

        func restoreIdleRing() {
            if scheduleRinging && supportsLEDAnimation {
                let animation = EchoMuseRingColors.animation(EchoMuseRingColors.alarm, timeout: Int(ScheduleEngine.ringDuration))
                control.sendJSON(["type": "led_anim", "anim": animation])
            } else {
                setRing(scheduleRinging ? EchoMuseRingColors.alarm : 0)
            }
        }

        func setRing(_ color: Int, listening: Bool = false) {
            // Voice indicators are solid. A frame paints them directly and replaces any alarm animation.
            control.sendJSON(EchoMuseRingColors.frameMessage(color, listening: listening))
        }

        func stopCapture(session: UInt32?, bounded: Bool, reason: String) {
            if bounded {
                control.sendJSON(["type": "mic_stop"])
            } else if let session {
                control.sendJSON(["type": "listen_close", "session": session, "reason": reason])
            }
        }

        func closeListen(session: UInt32, reason: String) {
            stopCapture(session: session, bounded: false, reason: reason)
            // EchoMuse closes the microphone gate and leaves the ring under controller control.
            restoreIdleRing()
        }
    }

    private final class Turn {
        let deviceID: String
        let session: UInt32?
        let followUpDepth: Int
        var isFollowUp: Bool { followUpDepth > 0 }
        var usesBoundedCapture: Bool { session == nil || isFollowUp }
        var sessionLabel: String { session.map(String.init) ?? "button" }
        var boundedCaptureLabel: String { isFollowUp ? "follow_up" : "button" }
        let socket: EchoMuseSocket
        let languageID: String
        let routingLanguage: ScheduleLanguage?
        let endOfSpeechThresholdRMS: Double
        let maximumSilenceBytes: Int
        let maximumCaptureSeconds: Int
        let noiseSuppressor: PCMNoiseSuppressor?
        var filteredMicrophoneEnergy = 0.0
        let capture: AsyncStream<Data>
        let captureInput: AsyncStream<Data>.Continuation
        var assistant: ESPHomeConnection?
        // While local routing is pending, Assist may listen but receives no microphone audio.
        var routing: Task<Void, Never>?
        var replay: Task<Void, Never>?
        let reply: AsyncStream<Data>
        let replyInput: AsyncStream<Data>.Continuation
        let converter: StreamingConverter
        var work: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var captureDeadline: Task<Void, Never>?
        var boundedCaptureEnd: Task<Void, Never>?
        var lastBoundedAudio: ContinuousClock.Instant?
        var audioAccepted = false
        var pendingCapture: [Data] = []
        var capturing = true
        var expectsReply = false
        var receivingReply = false
        var replyRingShown = false
        var replyBytes = 0
        var replyPeak = 0.0
        var speechSeconds = 0.0
        var silenceBytes = 0
        var confirmedTrailingSilenceBytes = 0
        var audioBytes = 0
        var microphoneEnergy = 0.0
        var loudestFrameRMS = 0.0

        init(deviceID: String, session: UInt32?, socket: EchoMuseSocket, languageID: String,
             routingLanguage: ScheduleLanguage?, parameters: EchoMuseDotParameters, followUpDepth: Int = 0) {
            self.deviceID = deviceID
            self.session = session
            self.followUpDepth = followUpDepth
            self.socket = socket
            self.languageID = languageID
            self.routingLanguage = routingLanguage
            endOfSpeechThresholdRMS = parameters.endOfSpeechThresholdRMS
            maximumSilenceBytes = parameters.silenceDurationLimit * EchoMuseAssistReplay.bytesPerSecond / 1000
            maximumCaptureSeconds = session == nil || followUpDepth > 0
                ? min(15, parameters.speechDurationLimit) : parameters.speechDurationLimit
            noiseSuppressor = parameters.noiseSuppression == true ? PCMNoiseSuppressor() : nil
            (capture, captureInput) = AsyncStream.makeStream()
            (reply, replyInput) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(400))
            converter = StreamingConverter(outputFormat: PCM.avFormat(for: AudioFormat(rate: 48000, width: 2, channels: 1))!)
        }

        func enqueueReply(_ buffer: AVAudioPCMBuffer?) -> Bool {
            guard let buffer else { return true }
            let data = PCM.data(fromInt16Interleaved: buffer)
            replyBytes += data.count
            guard replyBytes <= 120 * 96000 else { return false }
            replyPeak = max(replyPeak, PCM.peakInt16(data))
            if case .enqueued = replyInput.yield(data) { return true }
            return false
        }
    }

    private let scheduleVoice: ScheduleVoice
    private let speechState: VoiceServiceState
    private let configuration: EchoMuseConfiguration
    private var link: EchoMuseConfiguration.Link
    private var bannedIDs: Set<String>
    private var ringColors: EchoMuseRingColors
    private var wakeModels: [String: EchoMuseWakeModel]
    private var dotParameters: EchoMuseDotParameters
    private var satellites: [String: ESPHomeSatellite] = [:]
    private let log: (LogEntry.Level, String) -> Void
    private let state: (Result<UInt16, Error>) -> Void
    enum DiscoveryDecision: String { case pending, refused, approved }

    var onDiscovery: ((DiscoveredEchoDot, String?) -> DiscoveryDecision)?
    var onRegistered: ((DiscoveredEchoDot, Bool) -> Void)?
    var onAudioAvailability: ((String, Bool) -> Void)?
    var onScheduleStopRequested: ((String) throws -> Bool)?
    var onWakeUploadAvailability: ((String, Bool) -> Void)?
    /// Dot whose voice turn is in progress (nil when idle) and the turn's stage.
    var onTurnPhase: ((String?, EchoMuseTurnPhase) -> Void)?
    private let listener: NWListener
    private let discovery: NetService
    private var sockets: [ObjectIdentifier: EchoMuseSocket] = [:]
    private var dots: [String: Dot] = [:]
    private var modelUploads: [String: EchoMuseWakeUpload] = [:]
    private var active: Turn? {
        didSet {
            if active !== oldValue { onTurnPhase?(active?.deviceID, active == nil ? .idle : .listening) }
            guard oldValue?.deviceID != active?.deviceID else { return }
            if let id = oldValue?.deviceID { satellites[id]?.setVoiceInteraction(false) }
            if let id = active?.deviceID { satellites[id]?.setVoiceInteraction(true) }
        }
    }
    private var stopping = false
    private var lastRejectedAt: ContinuousClock.Instant?

    init(configuration: EchoMuseConfiguration, scheduleVoice: ScheduleVoice, speechState: VoiceServiceState,
         log: @escaping (LogEntry.Level, String) -> Void,
         state: @escaping (Result<UInt16, Error>) -> Void) throws {
        self.configuration = configuration
        self.scheduleVoice = scheduleVoice
        self.speechState = speechState
        link = configuration.link
        bannedIDs = configuration.bannedIDs
        ringColors = configuration.ringColors
        wakeModels = configuration.wakeModels
        dotParameters = configuration.dotParameters
        self.log = log
        self.state = state
        let tls: NWProtocolTLS.Options?
        switch configuration.link {
        case .tls(let identity, _):
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            tls = options
        case .plain:
            tls = nil
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.includePeerToPeer = false
        guard let port = NWEndpoint.Port(rawValue: configuration.port) else { throw EchoMuseFailure("Invalid EchoMuse port.") }
        listener = try NWListener(using: parameters, on: port)
        discovery = NetService(domain: "local.", type: "_emcontroller._tcp.",
                               name: "Wyoming Server EchoMuse", port: Int32(configuration.port))
        super.init()
        discovery.delegate = self
        if tls != nil {
            discovery.setTXTRecord(NetService.data(fromTXTRecord: ["tls_port": Data(String(configuration.port).utf8)]))
        }
        for satelliteConfig in configuration.satellites {
            satellites[satelliteConfig.deviceID] = try makeSatellite(satelliteConfig)
        }
    }

    private func makeSatellite(_ configuration: ESPHomeSatelliteConfiguration) throws -> ESPHomeSatellite {
        let id = configuration.deviceID
        let satellite = try ESPHomeSatellite(configuration: configuration) { [log] level, message in
            log(level, "\(id) · \(message)")
        }
        satellite.onVoiceMessage = { [weak self] peer, type, message in
            self?.handleVoice(peer, type: type, message: message)
        }
        satellite.onMediaCommand = { [weak self] command in
            guard let self, let dot = self.dots[id], let media = dot.media else {
                self?.log(.warning, "Media command declined: Echo audio is disconnected")
                return
            }
            guard self.modelUploads[id] == nil else {
                self.log(.warning, "Media command declined during a wake model upload")
                return
            }
            let canPlay = self.active?.deviceID != id && !dot.scheduleRinging
            media.command(command, canPlay: canPlay)
        }
        satellite.onAssistantLost = { [weak self] peer in
            guard let self, let turn = self.active, turn.assistant === peer else { return }
            self.assistFailed(turn, reason: "home_assistant_disconnected")
        }
        return satellite
    }

    func updateDevices(link: EchoMuseConfiguration.Link, bannedIDs: Set<String>,
                       configurations: [ESPHomeSatelliteConfiguration], persist: () throws -> Void) throws {
        let enabledIDs = Set(configurations.map(\.deviceID))
        var added: [String: ESPHomeSatellite] = [:]
        for configuration in configurations where satellites[configuration.deviceID] == nil {
            added[configuration.deviceID] = try makeSatellite(configuration)
        }
        try persist()
        self.link = link
        self.bannedIDs = bannedIDs
        for id in Array(satellites.keys) where !enabledIDs.contains(id) {
            for socket in Array(sockets.values) where socket.deviceID == id { socket.close() }
            satellites.removeValue(forKey: id)?.stop()
        }
        for (id, satellite) in added {
            satellites[id] = satellite
            satellite.start()
        }
    }

    func start() {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopping else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.stateUpdateHandler = { [weak self] next in
            Task { @MainActor in
                guard let self, !self.stopping else { return }
                switch next {
                case .ready:
                    self.state(.success(self.configuration.port))
                    self.discovery.publish()
                case .failed(let error): self.state(.failure(error))
                default: break
                }
            }
        }
        listener.start(queue: .main)
        for satellite in satellites.values { satellite.start() }
    }

    func netServiceDidPublish(_ sender: NetService) {
        guard !stopping else { return }
        log(.info, "Bonjour service advertised")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard !stopping else { return }
        log(.warning, "Bonjour advertisement failed; the EchoMuse port is available for static endpoints")
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        cancelActive(reason: "controller_stopped")
        discovery.stop()
        listener.cancel()
        for socket in Array(sockets.values) { socket.close() }
        for satellite in satellites.values { satellite.stop() }
    }

    func updateDotParameters(_ parameters: EchoMuseDotParameters, colors: EchoMuseRingColors) {
        let listeningChanged = ringColors.listening != colors.listening
        let volumeChanged = dotParameters.volumeLevel != parameters.volumeLevel
        let configChanged = NSDictionary(dictionary: dotParameters.configuration) != NSDictionary(dictionary: parameters.configuration)
        ringColors = colors
        dotParameters = parameters
        for dot in dots.values {
            let updateListening = listeningChanged && dot.supportsLEDAnimation
            if configChanged || updateListening {
                var message = parameters.configuration
                if updateListening { message["listeningAnim"] = listeningAnimation }
                dot.control.sendJSON(message)
            }
            if volumeChanged { sendVolume(to: dot) }
        }
    }

    private func sendVolume(to dot: Dot) {
        if let level = dotParameters.volumeLevel {
            dot.control.sendJSON(["type": "volume_set", "level": level])
        }
    }

    private var listeningAnimation: [String: Any] {
        EchoMuseRingColors.animation(ringColors.listening, listening: true, timeout: 30)
    }

    func uploadWakeModel(_ data: Data, fileName: String, to id: String) async throws -> EchoMuseWakeModel {
        guard !stopping, let dot = dots[id], dot.supportsWakeModels,
              dot.listenState == "local", dot.audio != nil else {
            throw EchoMuseFailure("The Echo Dot must be connected and listening locally before importing a model.")
        }
        guard !data.isEmpty, data.count <= EchoMuseWakeModel.maxBytes,
              modelUploads[id] == nil, active?.deviceID != id, dot.playback?.busy == false else {
            throw EchoMuseFailure("The model is too large or the Echo Dot is busy. Try again when it is idle.")
        }
        let upload = EchoMuseWakeUpload(control: dot.control)
        modelUploads[id] = upload
        var previousModel: String?
        let timeout = Task {
            try? await Task.sleep(for: .seconds(120))
            if !Task.isCancelled { upload.fail("The Echo Dot model transfer timed out.") }
        }
        defer {
            timeout.cancel()
            modelUploads.removeValue(forKey: id)
            dot.control.sendJSON(["type": "shell_close"])
            upload.socket?.close()
        }
        dot.control.sendJSON(["type": "shell_open"])
        do {
            let model = try await upload.install(data, fileName: fileName) { name, previous in
                guard !stopping, dots[id] === dot, active?.deviceID != id, dot.listenState == "local" else {
                    throw EchoMuseFailure("The Echo Dot became unavailable or busy during the upload. Try again.")
                }
                previousModel = previous
                dot.control.sendJSON(["type": "config", "owwModel": name])
            }
            guard !stopping, dots[id] === dot, dot.listenState == "local" else {
                throw EchoMuseFailure("The Echo Dot could not use the new classifier. WyomingServer will reapply the previous model when the Dot is reachable.")
            }
            wakeModels[id] = model
            log(.info, "\(id) wake word model installed and listening locally")
            return model
        } catch {
            if let previousModel {
                dots[id]?.control.sendJSON(["type": "config", "owwModel": previousModel])
                if wakeModels[id]?.name != previousModel {
                    wakeModels[id] = .init(name: previousModel, fileName: URL(fileURLWithPath: previousModel).lastPathComponent)
                }
            }
            throw error
        }
    }

    private func accept(_ connection: NWConnection) {
        guard case .hostPort(let address, _) = connection.endpoint,
              let bytes = NetworkAddressPolicy.parse(String(describing: address)),
              NetworkAddressPolicy().allows(addressBytes: bytes),
              sockets.count < link.deviceCount * 2 + 8 else {
            connection.cancel()
            return
        }
        let source = EchoMuseConfiguration.localIPv4(String(describing: address))
        if case .plain = link, source == nil { connection.cancel(); return }
        let socket = EchoMuseSocket(connection: connection, address: address, identifyPeer: { [weak self] token in
            switch self?.link {
            case .tls(_, let tokens):
                guard let token else { return nil }
                return tokens.first(where: { EchoMuseSocket.tokensMatch($0.value, token) })?.key
            case .plain(let addresses):
                return addresses.first(where: { $0.value == source })?.key
            case nil: return nil
            }
        })
        sockets[ObjectIdentifier(socket)] = socket
        socket.authorizeModelTransfer = { [weak self] id in
            guard let self, let upload = self.modelUploads[id], upload.socket == nil,
                  self.dots[id]?.control === upload.control, upload.control.address == address,
                  !self.bannedIDs.contains(id) else { return false }
            return true
        }
        socket.onModelTransferReady = { [weak self] socket in
            if let id = socket.deviceID { self?.modelUploads[id]?.attach(socket) }
        }
        socket.onMessage = { [weak self] in self?.received($0, opcode: $1, payload: $2) }
        socket.onAuthenticationRejected = { [weak self] in
            guard let self, self.lastRejectedAt?.duration(to: .now) ?? .seconds(30) >= .seconds(30) else { return }
            self.lastRejectedAt = .now
            self.log(.warning, "Refused an EchoMuse connection with a missing or unknown device token")
        }
        socket.onClose = { [weak self] in self?.disconnected($0) }
        socket.start()
    }

    private func received(_ socket: EchoMuseSocket, opcode: EchoMuseSocket.Opcode, payload: Data,
                          newlyApproved: Bool = false) {
        guard let path = socket.path else { return }
        guard let id = socket.deviceID else {
            receivePendingRegistration(socket, opcode: opcode, payload: payload)
            return
        }
        if bannedIDs.contains(id) {
            socket.sendJSON(["type": "refused"], closeAfter: true)
            return
        }
        if path == .modelTransfer {
            guard let upload = modelUploads[id], upload.socket === socket,
                  opcode == .binary || opcode == .text else { socket.close(); return }
            upload.receive(payload)
            return
        }
        if path == .data, opcode == .binary, let dot = dots[id], dot.audio === socket {
            receivedAudio(payload, from: id, dot: dot)
            return
        }
        guard opcode == .text, let message = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            socket.close()
            return
        }
        if path == .data {
            guard let dot = dots[id] else {
                log(.warning, "\(id) audio identification rejected (control_not_registered)")
                socket.close()
                return
            }
            guard dot.control.address == socket.address,
                  message["type"] as? String == "identify",
                  message["device_id"] as? String == nil || message["device_id"] as? String == id else {
                log(.warning, "\(id) audio identification rejected (identity_mismatch)")
                socket.close()
                return
            }
            let previous = dot.audio
            dot.audio = socket
            if previous !== socket {
                dot.media?.stop()
                let playback = EchoMusePlayback(socket: socket)
                dot.playback = playback
                let media = EchoMuseMediaPlayback(playback: playback, setVolume: { [weak dot] level in
                    dot?.control.sendJSON(["type": "volume_set", "level": level])
                }, changed: { [weak self, weak dot] status in
                    guard let self, let dot, self.dots[id] === dot, dot.audio === socket else { return }
                    self.satellites[id]?.setMediaStatus(status)
                }, log: { [log] level, message in log(level, "\(id) · \(message)") })
                dot.media = media
                media.receivedVolume(dot.speakerLevel ?? dotParameters.volumeLevel ?? 64)
            }
            if let previous, previous !== socket {
                if active?.socket === previous { cancelActive(reason: "data_reconnected") }
                previous.close()
            }
            onAudioAvailability?(id, true)
            log(.info, "\(id) audio connection ready")
            onWakeUploadAvailability?(id, dot.supportsWakeModels && dot.listenState == "local")
            return
        }
        guard let type = message["type"] as? String else { return }
        if type == "register" {
            guard message["device_id"] as? String == id else {
                log(.warning, "Refused an EchoMuse registration whose device ID did not match the approved device")
                socket.close()
                return
            }
            if dots[id]?.control === socket { return }
            dots[id]?.control.close()
            guard supportsLocalWake(message) else {
                log(.warning, "\(id) firmware does not support private wake sessions")
                socket.close()
                return
            }
            let capabilities = message["capabilities"] as? [String] ?? []
            let dot = Dot(control: socket, capabilities: capabilities)
            dots[id] = dot
            socket.sendJSON(["type": "ack", "device_id": id, "features": ["listen_session"]])
            var config = dotParameters.configuration
            config["owwOnDevice"] = "on"
            config["bargeInEnabled"] = false
            if dot.supportsLEDAnimation { config["listeningAnim"] = listeningAnimation }
            if dot.supportsWakeModels, let model = wakeModels[id] { config["owwModel"] = model.name }
            socket.sendJSON(config)
            sendVolume(to: dot)
            let source = String(describing: socket.address)
            let dotIP = EchoMuseConfiguration.localIPv4(source) ?? source
            log(.info, "Echo Dot registered: \(id) · Dot IP \(dotIP) · \(EchoMuseDiagnostics.registration(message))")
            let sent = EchoMuseDiagnostics.configurationSent(config, parameters: dotParameters, colors: ringColors)
            log(.info, "\(id) settings sent to Dot: \(sent)")
            let threshold = dotParameters.displayedEndOfSpeechThresholdDBFS
            let suppression = dotParameters.noiseSuppression == true
            let limit = dotParameters.speechDurationLimit
            let silence = dotParameters.silenceDurationLimit
            log(.info, "\(id) WyomingServer settings: silence_threshold_dbfs=\(threshold) noise_suppression=\(suppression) max_speech_seconds=\(limit) max_silence_ms=\(silence)")
            onRegistered?(DiscoveredEchoDot(id: id, address: dotIP), newlyApproved)
            return
        }
        guard let dot = dots[id], dot.control === socket else { socket.close(); return }
        switch type {
        case "listen_state":
            let reported = message["state"] as? String
            dot.listenState = ["local", "stream", "degraded"].first { $0 == reported } ?? "unknown"
            onWakeUploadAvailability?(id, dot.supportsWakeModels && dot.listenState == "local" && dot.audio != nil)
            let reason = EchoMuseDiagnostics.text(message["reason"]) ?? "unreported"
            let detail = "listen_state=\(dot.listenState) reason=\(reason)"
            if dot.listenState == "local" {
                log(.info, "\(id) wake word ready on the Echo Dot (\(detail))")
            } else if dot.listenState == "degraded" {
                log(.warning, "\(id) could not start local wake detection (\(detail))")
            } else {
                log(.info, "\(id) \(detail)")
            }
        case "oww_wake":
            guard let session = Self.sessionID(message), session != 0 else {
                log(.info, "\(id) wake declined session=none reason=missing_or_invalid_session listen_state=\(dot.listenState)")
                if active?.deviceID != id { dot.restoreIdleRing() }
                return
            }
            wake(id, dot: dot, session: session)
        case "listen_end":
            if let session = Self.sessionID(message), let active, active.deviceID == id,
               !active.usesBoundedCapture, active.session == session {
                finishCapture(active, reason: "device_ended", notify: false)
            }
        case "mute_state":
            guard let muted = message["muted"] as? Bool else { return }
            dot.muted = muted
            log(.info, "\(id) microphone \(muted ? "muted" : "unmuted")")
            if muted, active?.deviceID == id { cancelActive(reason: "muted") }
        case "button":
            log(.info, "\(id) \(EchoMuseDiagnostics.button(message))")
            guard Self.isActionTap(message) else { return }
            do {
                if try onScheduleStopRequested?(id) == true {
                    log(.info, "\(id) ringing stopped by the action button")
                    return
                }
            } catch {
                log(.warning, "\(id) could not save the stop requested by the action button")
                return
            }
            startActionButtonCapture(on: id, dot: dot, muted: message["muted"] as? Bool ?? dot.muted)
        case "volume_state":
            guard let level = message["level"] as? Int, (0...127).contains(level),
                  dot.speakerLevel != level else { return }
            dot.speakerLevel = level
            dot.media?.receivedVolume(level)
            log(.info, "\(id) speaker level \(level)/127")
        case "playback_stats":
            let stats = message["stats"] as? [String: Any]
            let fields: [(String, Int?)] = [
                ("periods", message["periods"] as? Int),
                ("underruns", message["underruns"] as? Int),
                ("bytes_received", stats?["bytesRecv"] as? Int),
                ("speaker_level", dot.speakerLevel),
            ]
            let details = fields.compactMap { key, value in value.map { "\(key)=\($0)" } }.joined(separator: " ")
            log(.info, "\(id) reported playback complete" + (details.isEmpty ? "" : " " + details))
        default: break
        }
    }

    nonisolated static func isActionTap(_ message: [String: Any]) -> Bool {
        guard message["clickType"] as? Int == 138, message["down"] as? Bool == false else { return false }
        let held = message["heldMs"] as? Int ?? 0
        return (0..<750).contains(held)
    }

    private func receivePendingRegistration(_ socket: EchoMuseSocket, opcode: EchoMuseSocket.Opcode, payload: Data) {
        guard socket.path == .control, opcode == .text,
              let message = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              message["type"] as? String == "register", let id = message["device_id"] as? String,
              EchoMuseConfiguration.validDeviceID(id) else {
            socket.close()
            return
        }
        if bannedIDs.contains(id) {
            socket.sendJSON(["type": "refused"], closeAfter: true)
            return
        }
        switch link {
        case .tls(_, let tokens) where tokens[id] != nil,
             .plain(let tokens) where tokens[id] != nil:
            socket.sendJSON(["type": "refused"], closeAfter: true)
            log(.warning, "Refused Echo Dot \(id). Check its configured token or IPv4 address.")
        default:
            guard supportsLocalWake(message) else {
                log(.warning, "\(id) firmware does not support private wake sessions")
                socket.sendJSON(["type": "refused"], closeAfter: true)
                return
            }
            let source = String(describing: socket.address)
            let token = socket.takeRegistrationToken()
            let dot = DiscoveredEchoDot(id: id, address: EchoMuseConfiguration.localIPv4(source) ?? source)
            let decision = onDiscovery?(dot, token) ?? .pending
            if decision == .approved {
                socket.approveRegistration(for: id)
                received(socket, opcode: opcode, payload: payload, newlyApproved: true)
            } else {
                socket.sendJSON(["type": decision.rawValue], closeAfter: true)
            }
        }
    }

    private func supportsLocalWake(_ message: [String: Any]) -> Bool {
        guard let capabilities = message["capabilities"] as? [String] else { return false }
        return capabilities.contains("oww_local_only") && capabilities.contains("mic") && capabilities.contains("speaker")
    }

    private static func sessionID(_ message: [String: Any]) -> UInt32? {
        (message["session"] as? Int).flatMap(UInt32.init(exactly:))
    }

    private func wake(_ id: String, dot: Dot, session: UInt32) {
        guard dot.lastSession != session else { return }
        dot.lastSession = session
        defer { dot.earlyAudio.removeAll(); dot.earlySession = nil }
        let context = "\(id) session=\(session)"
        let speech = speechState.snapshot()
        let language = speech.sttInstalled ? ScheduleLanguage(speech.language) : nil
        guard active == nil, dotParameters.wakeWordEnabled, !dot.muted, modelUploads[id] == nil,
              dot.listenState == "local", let audio = dot.audio, (dot.playback?.busy == false || dot.media?.active == true),
              language != nil || satellites[id]?.assistant != nil else {
            var reasons: [String] = []
            if let active { reasons.append("busy(active_dot=\(active.deviceID),active_session=\(active.sessionLabel))") }
            if modelUploads[id] != nil { reasons.append("changing_wake_model") }
            if !dotParameters.wakeWordEnabled { reasons.append("wake_word_disabled") }
            if dot.muted { reasons.append("muted") }
            if dot.listenState != "local" { reasons.append("listen_state=\(dot.listenState)") }
            if dot.audio == nil { reasons.append("dot_audio_unavailable") }
            if dot.playback?.busy == true { reasons.append("dot_playback_busy") }
            if language == nil && satellites[id]?.assistant == nil { reasons.append("assist_and_local_stt_unavailable") }
            dot.closeListen(session: session, reason: active == nil ? "busy_or_unavailable" : "busy")
            if let active, active.deviceID == id, !active.capturing {
                let isReply = active.replyRingShown
                dot.setRing(isReply ? ringColors.replying : ringColors.thinking)
            }
            log(.info, "\(context) wake declined reasons=\(reasons.joined(separator: ", "))")
            return
        }
        dot.media?.stop()
        let turn = Turn(deviceID: id, session: session, socket: audio, languageID: speech.language,
                        routingLanguage: language, parameters: dotParameters)
        active = turn
        startVoiceRouting(turn)
        guard active === turn else { return }
        limitCapture(turn)
        dot.control.sendJSON(["type": "listen_ack", "session": session])
        dot.setRing(ringColors.listening, listening: true)
        log(.info, "\(context) wake accepted (\(language == nil ? "direct Assist" : "local voice routing"))")
        if dot.earlySession == session, dot.earlySince.duration(to: .now) < .seconds(3) {
            for pcm in dot.earlyAudio { feed(pcm, to: turn) }
        }
    }

    private func startActionButtonCapture(on id: String, dot: Dot, muted: Bool) {
        let speech = speechState.snapshot()
        let language = speech.sttInstalled ? ScheduleLanguage(speech.language) : nil
        let unavailable: String?
        if muted { unavailable = "muted" }
        else if active != nil || modelUploads[id] != nil || (dot.playback?.busy == true && dot.media?.active != true) { unavailable = "busy" }
        else if dot.audio == nil { unavailable = "audio_unavailable" }
        else if language == nil && satellites[id]?.assistant == nil { unavailable = "assist_and_local_stt_unavailable" }
        else { unavailable = nil }
        if let unavailable {
            log(.info, "\(id) action button listening declined reason=\(unavailable)")
            return
        }
        guard let audio = dot.audio else { return }
        dot.media?.stop()
        let turn = Turn(deviceID: id, session: nil, socket: audio, languageID: speech.language,
                        routingLanguage: language, parameters: dotParameters)
        active = turn
        startVoiceRouting(turn)
        guard active === turn else { return }
        openBoundedCapture(turn, on: dot)
        log(.info, "\(id) listening after action button")
    }

    private func openBoundedCapture(_ turn: Turn, on dot: Dot) {
        limitCapture(turn)
        dot.control.sendJSON(["type": "mic_start", "lock_mic": true])
        dot.setRing(ringColors.listening, listening: true)
    }

    private func limitCapture(_ turn: Turn) {
        let seconds = turn.maximumCaptureSeconds
        turn.captureDeadline = Task { [weak self, weak turn] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let turn, self.active === turn, turn.capturing else { return }
            if turn.usesBoundedCapture && turn.audioBytes == 0 {
                self.cancelActive(reason: "\(turn.boundedCaptureLabel)_silence")
            } else {
                self.finishCapture(turn, reason: "maximum_speech_duration")
            }
        }
    }

    private func openFollowUp(after turn: Turn) -> Bool {
        guard active === turn, turn.followUpDepth < 2,
              let language = turn.routingLanguage, let dot = dots[turn.deviceID],
              !dot.muted, turn.session == nil || dot.listenState == "local", dot.audio === turn.socket,
              scheduleVoice.awaitingAnswer(on: turn.deviceID, language: language) else { return false }
        let answer = Turn(deviceID: turn.deviceID, session: turn.session, socket: turn.socket,
                          languageID: turn.languageID, routingLanguage: language,
                          parameters: dotParameters, followUpDepth: turn.followUpDepth + 1)
        complete(turn, continuingWith: answer)
        startLocalRouting(answer, language: language)
        openBoundedCapture(answer, on: dot)
        log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) listening for local clarification")
        return true
    }

    private func startVoiceRouting(_ turn: Turn) {
        if let language = turn.routingLanguage {
            startLocalRouting(turn, language: language)
            if let assistant = satellites[turn.deviceID]?.assistant {
                openAssist(turn, with: assistant)
            }
        } else {
            startAssist(turn)
        }
    }

    private func startLocalRouting(_ turn: Turn, language: ScheduleLanguage) {
        turn.routing = Task { [weak self, weak turn] in
            guard let self, let turn else { return }
            do {
                let format = AudioFormat(rate: 16000, width: 2, channels: 1)
                let session = try await AppleSpeechToTextEngine().beginTranscription(language: turn.languageID, format: format)
                let text = try await withTaskCancellationHandler {
                    for await chunk in turn.capture {
                        try Task.checkCancellation()
                        try await session.appendAudio(chunk)
                    }
                    try Task.checkCancellation()
                    return try await session.finish()
                } onCancel: {
                    Task { await session.cancel() }
                }
                guard !Task.isCancelled, self.active === turn else { return }
                if let reply = self.scheduleVoice.reply(to: text, on: turn.deviceID, language: language,
                                                        languageID: turn.languageID, isFollowUp: turn.isFollowUp) {
                    self.respondLocally(reply, to: turn, allowFollowUp: true)
                } else if turn.isFollowUp {
                    if self.scheduleVoice.awaitingAnswer(on: turn.deviceID, language: language) {
                        self.respondLocally(ScheduleWords(language).unclearFollowUp, to: turn)
                    } else {
                        self.complete(turn)
                    }
                } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          self.satellites[turn.deviceID]?.assistant == nil {
                    self.respondLocally(ScheduleWords(language).noTranscription, to: turn)
                } else {
                    self.startAssist(turn)
                }
            } catch {
                guard !Task.isCancelled, self.active === turn else { return }
                self.log(.warning, "\(turn.deviceID) local transcription failed")
                self.startAssist(turn)
            }
        }
    }

    private func startAssist(_ turn: Turn) {
        guard active === turn else { return }
        if turn.isFollowUp {
            cancelActive(reason: "follow_up_transcription_unavailable")
            return
        }
        turn.captureInput.finish()
        turn.routing?.cancel()
        turn.routing = nil
        if let assistant = turn.assistant {
            setReplyDeadline(for: turn, seconds: turn.audioAccepted ? 60 : 12)
            if turn.audioAccepted { flushAssistAudio(turn, to: assistant) }
            return
        }
        guard let assistant = satellites[turn.deviceID]?.assistant else {
            if let language = turn.routingLanguage {
                finishCapture(turn, reason: "assist_unavailable")
                respondLocally(ScheduleWords(language).assistUnavailable, to: turn)
            } else {
                cancelActive(reason: "assist_unavailable", abortPipeline: false)
            }
            return
        }
        setReplyDeadline(for: turn, seconds: 12)
        openAssist(turn, with: assistant)
    }

    private func openAssist(_ turn: Turn, with assistant: ESPHomeConnection) {
        turn.assistant = assistant
        assistant.requestVoice(start: true)
    }

    private func assistFailed(_ turn: Turn, reason: String) {
        if turn.routing != nil {
            turn.assistant = nil
            turn.audioAccepted = false
        } else {
            cancelActive(reason: reason, abortPipeline: false)
        }
    }

    private func respondLocally(_ text: String, to turn: Turn, allowFollowUp: Bool = false) {
        guard active === turn else { return }
        turn.deadline?.cancel()
        turn.pendingCapture.removeAll()
        let assistant = turn.assistant
        turn.assistant = nil
        if let assistant {
            assistant.requestVoice(start: false)
            log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) Assist cancelled before sending audio (local command)")
        }
        turn.work = Task { [weak self, weak turn] in
            guard let self, let turn, let playback = self.dots[turn.deviceID]?.playback else { return }
            do {
                let speech = try await EchoMusePlayback.speech(text, state: self.speechState, language: turn.languageID)
                guard self.active === turn else { return }
                await self.dots[turn.deviceID]?.media?.waitUntilStopped()
                try Task.checkCancellation()
                guard self.active === turn else { return }
                let played = try await playback.play(EchoMusePlayback.chunks(speech)) {
                    self.showReplyRing(for: turn)
                }
                if played, allowFollowUp, self.openFollowUp(after: turn) { return }
            } catch {
                if !Task.isCancelled { self.log(.warning, "\(turn.deviceID) could not play the local voice response") }
            }
            self.complete(turn)
        }
    }

    private func receivedAudio(_ message: Data, from id: String, dot: Dot) {
        guard let frame = EchoMuseCaptureFrame(message) else { return }
        switch frame {
        case .wake(let session, let pcm):
            if let active, active.deviceID == id, !active.usesBoundedCapture, active.session == session {
                feed(pcm, to: active)
                return
            }
            guard dot.lastSession != session else { return }
            if dot.earlySession != session || dot.earlySince.duration(to: .now) >= .seconds(3) {
                dot.earlySession = session
                dot.earlyAudio.removeAll()
                dot.earlySince = .now
            }
            if dot.earlyAudio.count < 24 { dot.earlyAudio.append(pcm) }
        case .bounded(let pcm):
            guard let active, active.deviceID == id, active.usesBoundedCapture else { return }
            feed(pcm, to: active)
        case .speechEnded:
            guard let active, active.deviceID == id, active.usesBoundedCapture else { return }
            finishCapture(active, reason: "\(active.boundedCaptureLabel)_end_of_speech")
        case .noSpeech:
            guard let active, active.deviceID == id, active.usesBoundedCapture, active.capturing else { return }
            cancelActive(reason: "\(active.boundedCaptureLabel)_silence")
        }
    }

    private func feed(_ pcm: Data, to turn: Turn) {
        guard turn.capturing, active === turn else { return }
        let limit = turn.maximumCaptureSeconds * EchoMuseAssistReplay.bytesPerSecond
        let remaining = limit - turn.audioBytes
        let input = pcm.count <= remaining ? pcm : Data(pcm.prefix(remaining))
        if turn.audioBytes == 0 { log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) microphone audio received (16 kHz mono PCM)") }
        turn.audioBytes += input.count
        let output = turn.noiseSuppressor?.process(input) ?? input
        if turn.routing == nil, turn.audioAccepted, let assistant = turn.assistant {
            assistant.sendAudio(output)
        } else {
            if !turn.isFollowUp { turn.pendingCapture.append(output) }
            if turn.routing != nil { turn.captureInput.yield(output) }
        }
        let seconds = Double(input.count) / Double(EchoMuseAssistReplay.bytesPerSecond)
        let rawLevel = Self.rms(input)
        let level = turn.noiseSuppressor == nil ? rawLevel : Self.rms(output)
        turn.microphoneEnergy += rawLevel * rawLevel * Double(input.count)
        turn.filteredMicrophoneEnergy += level * level * Double(input.count)
        turn.loudestFrameRMS = max(turn.loudestFrameRMS, rawLevel)
        if turn.audioBytes == limit {
            finishCapture(turn, reason: "maximum_speech_duration")
            return
        }
        if turn.usesBoundedCapture {
            watchBoundedCaptureEnd(turn)
            return
        }
        // Local routing must decide when the user has stopped before Assist sees any audio.
        if level >= turn.endOfSpeechThresholdRMS {
            turn.speechSeconds += seconds
            turn.silenceBytes = 0
        } else {
            turn.silenceBytes += input.count
        }
        if turn.speechSeconds >= 0.16 {
            if turn.silenceBytes >= turn.maximumSilenceBytes {
                turn.confirmedTrailingSilenceBytes = turn.silenceBytes
                finishCapture(turn, reason: "end_of_speech")
            }
        } else if turn.silenceBytes >= 5 * EchoMuseAssistReplay.bytesPerSecond {
            finishCapture(turn, reason: "end_of_speech")
        }
    }

    private func watchBoundedCaptureEnd(_ turn: Turn) {
        turn.lastBoundedAudio = .now
        guard turn.boundedCaptureEnd == nil else { return }
        // Some Dots stop sending gated PCM without sending the end-of-speech frame.
        turn.boundedCaptureEnd = Task { [weak self, weak turn] in
            while !Task.isCancelled, let lastAudio = turn?.lastBoundedAudio {
                try? await Task.sleep(until: lastAudio.advanced(by: .milliseconds(1400)), clock: .continuous)
                guard !Task.isCancelled, let self, let turn, self.active === turn, turn.capturing else { return }
                if turn.lastBoundedAudio == lastAudio {
                    self.finishCapture(turn, reason: "\(turn.boundedCaptureLabel)_audio_idle")
                    return
                }
            }
        }
    }

    private static func rms(_ pcm: Data) -> Double {
        pcm.withUnsafeBytes { bytes in
            var sum = 0.0
            for index in stride(from: 0, to: bytes.count, by: 2) {
                let bits = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
                let sample = Double(Int16(bitPattern: bits)) / 32768
                sum += sample * sample
            }
            return (sum / Double(bytes.count / 2)).squareRoot()
        }
    }

    private static func elapsedSeconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    private static func decibelsFS(_ rms: Double) -> String {
        rms > 0 ? String(format: "%.1f", 20 * log10(rms)) : "-inf"
    }

    private func finishCapture(_ turn: Turn, reason: String, notify: Bool = true) {
        guard active === turn, turn.capturing else { return }
        turn.capturing = false
        onTurnPhase?(turn.deviceID, .processing)
        turn.captureDeadline?.cancel()
        turn.boundedCaptureEnd?.cancel()
        if let dot = dots[turn.deviceID] {
            if notify {
                dot.stopCapture(session: turn.session, bounded: turn.usesBoundedCapture, reason: reason)
            }
            dot.setRing(ringColors.thinking)
        }
        turn.captureInput.finish()
        if turn.routing != nil {
            turn.deadline?.cancel()
            turn.deadline = Task { [weak self, weak turn] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, let turn else { return }
                self.log(.warning, "\(turn.deviceID) local transcription timed out")
                self.startAssist(turn)
            }
        } else if turn.audioAccepted, turn.replay == nil {
            turn.assistant?.sendAudio(end: true)
        }
        let duration = LogStore.seconds(Double(turn.audioBytes) / 32000)
        let meanRMS = turn.audioBytes > 0 ? (turn.microphoneEnergy / Double(turn.audioBytes)).squareRoot() : 0
        var levels = "mic_rms_dbfs=\(Self.decibelsFS(meanRMS)) mic_loudest_frame_dbfs=\(Self.decibelsFS(turn.loudestFrameRMS))"
        if turn.noiseSuppressor != nil, turn.audioBytes > 0 {
            let filtered = (turn.filteredMicrophoneEnergy / Double(turn.audioBytes)).squareRoot()
            levels += " filtered_rms_dbfs=\(Self.decibelsFS(filtered))"
        }
        log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) capture ended (\(reason), \(duration), \(turn.audioBytes) bytes received) \(levels)")
    }

    private func handleVoice(_ peer: ESPHomeConnection, type: ESPHomeConnection.Message, message: ESPHomeProtobuf) {
        guard let turn = active, turn.assistant === peer else { return }
        switch type {
        case .voiceResponse:
            guard !turn.audioAccepted else { return }
            guard message.number(1) == 0, message.number(2) == 0 else {
                log(.warning, "\(turn.deviceID) Home Assistant rejected the ESPHome voice run")
                assistFailed(turn, reason: "assist_rejected")
                return
            }
            turn.audioAccepted = true
            log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) Home Assistant accepted API audio")
            guard turn.routing == nil else { return }
            setReplyDeadline(for: turn, seconds: 60)
            flushAssistAudio(turn, to: peer)
        case .voiceEvent:
            let event = message.number(1)
            if turn.routing != nil {
                if event == 3 { // STT started; Home Assistant now reports the satellite as listening.
                    log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) Assist listening while audio stays local")
                }
                if event == 0 || event == 2 { assistFailed(turn, reason: "assist_ended_during_local_routing") }
                return
            }
            switch event {
            case 0: // Error.
                let code = message.assistErrorCode ?? "unavailable"
                log(.warning, "\(turn.deviceID) session=\(turn.sessionLabel) Home Assistant Assist reported an error code=\(code)")
                cancelActive(reason: "assist_error", abortPipeline: false)
            case 2: // Run ended. The TTS stream can still be playing or about to start.
                finishCapture(turn, reason: "assist_end_of_speech")
                if !turn.expectsReply && !turn.receivingReply {
                    log(.info, "\(turn.deviceID) Assist completed without a spoken reply")
                    complete(turn)
                } else if !turn.receivingReply { setReplyDeadline(for: turn, seconds: 10) }
            case 4, 12:
                if let replay = turn.replay {
                    replay.cancel()
                    turn.replay = nil
                    peer.sendAudio(end: true)
                }
                finishCapture(turn, reason: "assist_end_of_speech")
            case 8: turn.expectsReply = true // TTS generated.
            case 98: startReply(turn)
            case 99: finishReply(turn)
            default: break
            }
        case .voiceAudio:
            guard turn.routing == nil else { return }
            if let pcm = message.bytes(1), !pcm.isEmpty { receiveReply(pcm, for: turn) }
            if message.number(2) != 0 { finishReply(turn) }
        default: break
        }
    }

    private func flushAssistAudio(_ turn: Turn, to peer: ESPHomeConnection) {
        let pending = turn.pendingCapture
        turn.pendingCapture.removeAll()
        if turn.routingLanguage != nil, !turn.capturing {
            let replay = EchoMuseAssistReplay(pending, trailingSilenceBytes: turn.confirmedTrailingSilenceBytes)
            turn.replay = Task { [weak self, weak turn] in
                guard let self, let turn else { return }
                defer { turn.replay = nil }
                let started = ContinuousClock.now
                var next = started
                for pcm in replay.chunks {
                    try? await Task.sleep(until: next, clock: .continuous)
                    guard !Task.isCancelled, self.active === turn else { return }
                    peer.sendAudio(pcm)
                    next = .now.advanced(by: EchoMuseAssistReplay.delay(afterBytes: pcm.count))
                }
                if self.active === turn, !Task.isCancelled {
                    peer.sendAudio(end: true)
                    let elapsed = LogStore.seconds(Self.elapsedSeconds(since: started))
                    let audio = LogStore.seconds(replay.duration)
                    let trimmed = LogStore.seconds(replay.trimmedDuration)
                    self.log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) Assist audio replayed (\(audio) audio in \(elapsed), \(trimmed) trailing silence removed)")
                    if !turn.receivingReply { self.setReplyDeadline(for: turn, seconds: 60) }
                }
            }
        } else {
            for pcm in pending where active === turn { peer.sendAudio(pcm) }
            if active === turn, !turn.capturing { peer.sendAudio(end: true) }
        }
    }

    private func setReplyDeadline(for turn: Turn, seconds: Int) {
        turn.deadline?.cancel()
        turn.deadline = Task { [weak self, weak turn] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let turn, self.active === turn else { return }
            self.log(.warning, "\(turn.deviceID) timed out waiting for Home Assistant voice audio")
            self.cancelActive(reason: "timeout")
        }
    }

    private func startReply(_ turn: Turn) {
        guard active === turn, turn.work == nil else { return }
        finishCapture(turn, reason: "reply_started")
        guard active === turn else { return }
        turn.receivingReply = true
        setReplyDeadline(for: turn, seconds: 20)
        turn.work = Task { [weak self, weak turn] in
            guard let self, let turn else { return }
            do {
                try await self.play(for: turn)
                guard self.active === turn else { return }
                self.complete(turn)
            } catch is CancellationError {
                return
            } catch {
                guard self.active === turn else { return }
                self.log(.warning, "\(turn.deviceID) Echo Dot playback failed")
                self.cancelActive(reason: "playback_failed")
            }
        }
    }

    private func receiveReply(_ pcm: Data, for turn: Turn) {
        guard pcm.count.isMultiple(of: 2), pcm.count <= 16384 else {
            cancelActive(reason: "invalid_reply_audio")
            return
        }
        startReply(turn)
        guard active === turn, turn.receivingReply else { return }
        do {
            let format = AudioFormat(rate: 16000, width: 2, channels: 1)
            guard let buffer = PCM.makeBuffer(pcm: pcm, format: format),
                  try turn.enqueueReply(turn.converter.convert(buffer)) else { throw EchoMuseFailure("Reply buffer full.") }
            setReplyDeadline(for: turn, seconds: 20)
        } catch {
            log(.warning, "\(turn.deviceID) could not convert or buffer the Home Assistant reply")
            cancelActive(reason: "reply_audio_failed")
        }
    }

    private func finishReply(_ turn: Turn) {
        guard active === turn, turn.receivingReply else { return }
        turn.receivingReply = false
        turn.deadline?.cancel()
        do {
            guard try turn.enqueueReply(turn.converter.flush()) else { throw EchoMuseFailure("Reply buffer full.") }
            turn.replyInput.finish()
        } catch {
            cancelActive(reason: "reply_audio_failed")
        }
    }

    private func play(for turn: Turn) async throws {
        guard let playback = dots[turn.deviceID]?.playback else { throw CancellationError() }
        await dots[turn.deviceID]?.media?.waitUntilStopped()
        try Task.checkCancellation()
        guard active === turn else { return }
        let played = try await playback.play(turn.reply) {
            showReplyRing(for: turn)
            log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) forwarding Home Assistant TTS to the Echo Dot")
        }
        guard active === turn else { return }
        turn.assistant?.playbackFinished(success: played)
        if played {
            let peak = Self.decibelsFS(turn.replyPeak)
            let ring = String(format: "#%06X", ringColors.replying)
            log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) reply audio sent (\(LogStore.seconds(Double(turn.replyBytes) / 96000))) pcm_peak_dbfs=\(peak) reply_ring=\(ring)")
            if turn.replyPeak == 0 { log(.warning, "\(turn.deviceID) Home Assistant reply PCM contained only silence") }
        } else {
            log(.warning, "\(turn.deviceID) Home Assistant returned no playable TTS")
        }
    }

    var scheduleReadyDots: Set<String> {
        Set(dots.keys.filter { readyForSchedule($0) })
    }

    private func readyForSchedule(_ id: String) -> Bool {
        !stopping && active?.deviceID != id && modelUploads[id] == nil && (dots[id]?.playback?.busy == false || dots[id]?.media?.active == true)
    }

    func setScheduleRinging(_ ringing: Bool, on id: String) {
        guard let dot = dots[id], dot.scheduleRinging != ringing else { return }
        dot.scheduleRinging = ringing
        if active?.deviceID != id { dot.restoreIdleRing() }
        if !ringing { resumePendingMedia(on: id) }
    }

    func playSchedule(_ item: Schedule, announce: Bool) async -> Bool {
        guard readyForSchedule(item.dotID), let playback = dots[item.dotID]?.playback else { return false }
        dots[item.dotID]?.media?.stop()
        await dots[item.dotID]?.media?.waitUntilStopped()
        guard readyForSchedule(item.dotID), dots[item.dotID]?.playback === playback else { return false }
        do {
            let played = try await playback.play(EchoMusePlayback.chunks(EchoMusePlayback.chime), leadFrames: 5)
            guard played, announce, readyForSchedule(item.dotID), dots[item.dotID]?.playback === playback else { return played }
            let configured = speechState.snapshot().language
            let languageID = item.language ?? configured
            guard let language = ScheduleLanguage(languageID) else { return played }
            let words = ScheduleWords(language).ring(item)
            do {
                let speech = try await EchoMusePlayback.speech(words, state: speechState, language: languageID)
                guard readyForSchedule(item.dotID), dots[item.dotID]?.playback === playback else { return played }
                _ = try await playback.play(EchoMusePlayback.chunks(speech), leadFrames: 5)
            } catch {
                if !Task.isCancelled { log(.warning, "\(item.dotID) schedule announcement unavailable") }
            }
            return played
        } catch {
            if !Task.isCancelled { log(.warning, "\(item.dotID) schedule chime could not be played") }
            return false
        }
    }

    private func showReplyRing(for turn: Turn) {
        guard active === turn, !turn.replyRingShown else { return }
        turn.replyRingShown = true
        onTurnPhase?(turn.deviceID, .replying)
        dots[turn.deviceID]?.setRing(ringColors.replying)
    }

    private func complete(_ turn: Turn, continuingWith next: Turn? = nil) {
        guard active === turn else { return }
        turn.deadline?.cancel()
        turn.captureDeadline?.cancel()
        turn.boundedCaptureEnd?.cancel()
        turn.replay?.cancel()
        turn.routing?.cancel()
        if next == nil { dots[turn.deviceID]?.restoreIdleRing() }
        active = next
        if next == nil { resumePendingMedia(on: turn.deviceID) }
    }

    private func cancelActive(reason: String, abortPipeline: Bool = true) {
        guard let turn = active else { return }
        // Clear state first: a failed write can synchronously close the ESPHome peer.
        active = nil
        if let dot = dots[turn.deviceID] {
            if turn.capturing {
                dot.stopCapture(session: turn.session, bounded: turn.usesBoundedCapture, reason: reason)
            }
            dot.restoreIdleRing()
        }
        log(.info, "\(turn.deviceID) session=\(turn.sessionLabel) turn cancelled reason=\(reason)")
        turn.work?.cancel()
        turn.replay?.cancel()
        turn.routing?.cancel()
        turn.captureDeadline?.cancel()
        turn.boundedCaptureEnd?.cancel()
        turn.captureInput.finish()
        turn.deadline?.cancel()
        turn.replyInput.finish()
        if abortPipeline { turn.assistant?.requestVoice(start: false) }
        resumePendingMedia(on: turn.deviceID)
    }

    private func resumePendingMedia(on id: String) {
        guard !stopping, active?.deviceID != id, modelUploads[id] == nil,
              let dot = dots[id], !dot.scheduleRinging else { return }
        dot.media?.resumePending()
    }

    private func disconnected(_ socket: EchoMuseSocket) {
        sockets.removeValue(forKey: ObjectIdentifier(socket))
        guard let id = socket.deviceID else { return }
        if let upload = modelUploads[id], upload.socket === socket || upload.control === socket {
            upload.fail("The Echo Dot disconnected during the model upload.")
        }
        guard let dot = dots[id] else { return }
        if dot.control === socket || dot.audio === socket {
            if active?.deviceID == id { cancelActive(reason: "echo_disconnected") }
            dot.media?.stop()
            satellites[id]?.setMediaStatus(ESPHomeMediaPlayer.Status())
            dots.removeValue(forKey: id)
            onWakeUploadAvailability?(id, false)
            onAudioAvailability?(id, false)
            dot.control.close()
            dot.audio?.close()
            log(.info, "\(id) disconnected")
        }
    }
}
