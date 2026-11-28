import AVFoundation
import Foundation
import Network
import Security
import WyomingKit

struct DiscoveredEchoDot: Identifiable, Equatable {
    let id: String
    let address: String
}

@MainActor
final class EchoMuseController: NSObject, @preconcurrency NetServiceDelegate {
    @MainActor
    private final class Dot {
        let control: EchoMuseSocket
        let supportsLEDAnimation: Bool
        let supportsWakeModels: Bool
        var audio: EchoMuseSocket?
        var listenState = "unknown"
        var lastSession: UInt32?
        var earlySession: UInt32?
        var earlyAudio: [Data] = []
        var earlySince = ContinuousClock.now

        init(control: EchoMuseSocket, capabilities: [String]) {
            self.control = control
            supportsLEDAnimation = capabilities.contains("led_anim")
            supportsWakeModels = capabilities.contains("oww_shadow")
        }

        func clearRing() {
            setRing(0, timeout: 0)
        }

        func setRing(_ color: Int, listening: Bool = false, timeout: Int) {
            if supportsLEDAnimation {
                let animation = timeout == 0 ? ["pattern": "off"]
                    : EchoMuseRingColors.animation(color, listening: listening, timeout: timeout)
                control.sendJSON(["type": "led_anim", "anim": animation])
            } else {
                let rgb = EchoMuseRingColors.rgb(color)
                let leds = (0..<12).map { ["id": $0, "r": rgb[0], "g": rgb[1], "b": rgb[2]] }
                control.sendJSON(["type": "leds", "leds": leds, "listening": listening])
            }
        }

        func closeListen(session: UInt32, reason: String) {
            control.sendJSON(["type": "listen_close", "session": session, "reason": reason])
            // EchoMuse closes the microphone gate and leaves the ring under controller control.
            clearRing()
        }
    }

    private final class Turn {
        let deviceID: String
        let session: UInt32
        let socket: EchoMuseSocket
        let assistant: ESPHomeConnection
        let reply: AsyncStream<Data>
        let replyInput: AsyncStream<Data>.Continuation
        let converter: StreamingConverter
        var work: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var audioAccepted = false
        var pendingCapture: [Data] = []
        var capturing = true
        var expectsReply = false
        var receivingReply = false
        var playbackOpen = false
        var replyRingShown = false
        var replyBytes = 0
        var speechSeconds = 0.0
        var silenceSeconds = 0.0
        var audioBytes = 0
        var microphoneEnergy = 0.0
        var loudestFrameRMS = 0.0

        init(deviceID: String, session: UInt32, socket: EchoMuseSocket, assistant: ESPHomeConnection) {
            self.deviceID = deviceID
            self.session = session
            self.socket = socket
            self.assistant = assistant
            (reply, replyInput) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(400))
            converter = StreamingConverter(outputFormat: PCM.avFormat(for: AudioFormat(rate: 48000, width: 2, channels: 1))!)
        }

        func enqueueReply(_ buffer: AVAudioPCMBuffer?) -> Bool {
            guard let buffer else { return true }
            let data = PCM.data(fromInt16Interleaved: buffer)
            replyBytes += data.count
            guard replyBytes <= 120 * 96000 else { return false }
            if case .enqueued = replyInput.yield(data) { return true }
            return false
        }
    }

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
    var onWakeUploadAvailability: ((String, Bool) -> Void)?
    private let listener: NWListener
    private let discovery: NetService
    private var sockets: [ObjectIdentifier: EchoMuseSocket] = [:]
    private var dots: [String: Dot] = [:]
    private var modelUploads: [String: EchoMuseWakeUpload] = [:]
    private var changingModelIDs = Set<String>()
    private var active: Turn?
    private var stopping = false
    private var lastRejectedAt: ContinuousClock.Instant?

    init(configuration: EchoMuseConfiguration, log: @escaping (LogEntry.Level, String) -> Void,
         state: @escaping (Result<UInt16, Error>) -> Void) throws {
        self.configuration = configuration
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
        satellite.onAssistantLost = { [weak self] peer in
            if self?.active?.assistant === peer { self?.cancelActive(reason: "home_assistant_disconnected", abortPipeline: false) }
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
        let configChanged = dotParameters != parameters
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
              modelUploads[id] == nil, active?.deviceID != id else {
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
            changingModelIDs.remove(id)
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
                changingModelIDs.insert(id)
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
            if let previous, previous !== socket {
                if active?.socket === previous { cancelActive(reason: "data_reconnected") }
                previous.close()
            }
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
            log(.info, "Echo Dot registered: \(id) · Dot IP \(dotIP)")
            onRegistered?(DiscoveredEchoDot(id: id, address: dotIP), newlyApproved)
            return
        }
        guard let dot = dots[id], dot.control === socket else { socket.close(); return }
        switch type {
        case "listen_state":
            let reported = message["state"] as? String
            dot.listenState = ["local", "stream", "degraded"].first { $0 == reported } ?? "unknown"
            onWakeUploadAvailability?(id, dot.supportsWakeModels && dot.listenState == "local" && dot.audio != nil)
            if dot.listenState == "local" {
                log(.info, "\(id) wake word ready on the Echo Dot")
            } else if dot.listenState == "degraded" {
                log(.warning, "\(id) could not start local wake detection; check the wake model on the Dot")
            }
        case "oww_wake":
            guard let session = Self.sessionID(message), session != 0 else {
                log(.info, "\(id) wake declined session=none reason=missing_or_invalid_session listen_state=\(dot.listenState)")
                if active?.deviceID != id { dot.clearRing() }
                return
            }
            wake(id, dot: dot, session: session)
        case "listen_end":
            if active?.deviceID == id, active?.session == Self.sessionID(message), let active {
                finishCapture(active, reason: "device_ended", notify: false)
            }
        case "mute_state":
            if message["muted"] as? Bool == true, active?.deviceID == id { cancelActive(reason: "muted") }
        case "playback_stats":
            log(.info, "\(id) reported playback complete")
        default: break
        }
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
        let satellite = satellites[id]
        let context = "\(id) session=\(session)"
        guard active == nil, dotParameters.wakeWordEnabled, !changingModelIDs.contains(id),
              dot.listenState == "local", let audio = dot.audio,
              let assistant = satellite?.assistant else {
            var reasons: [String] = []
            if let active {
                reasons.append("busy(active_dot=\(active.deviceID),active_session=\(active.session))")
            }
            if changingModelIDs.contains(id) { reasons.append("changing_wake_model") }
            if !dotParameters.wakeWordEnabled { reasons.append("wake_word_disabled") }
            if dot.listenState != "local" { reasons.append("listen_state=\(dot.listenState)") }
            if dot.audio == nil { reasons.append("dot_audio_unavailable") }
            if let satellite {
                if satellite.assistant == nil {
                    reasons.append(satellite.hasAPIConnection ? "voice_not_subscribed" : "esphome_api_not_connected")
                }
            } else { reasons.append("satellite_unavailable") }
            dot.closeListen(session: session, reason: active == nil ? "busy_or_unavailable" : "busy")
            if let active, active.deviceID == id, !active.capturing {
                let isReply = active.replyRingShown
                dot.setRing(isReply ? ringColors.replying : ringColors.thinking, timeout: isReply ? 120 : 60)
            }
            log(.info, "\(context) wake declined reasons=\(reasons.joined(separator: "; "))")
            return
        }
        let turn = Turn(deviceID: id, session: session, socket: audio, assistant: assistant)
        active = turn
        assistant.requestVoice(start: true)
        guard active === turn else { return }
        dot.control.sendJSON(["type": "listen_ack", "session": session])
        dot.setRing(ringColors.listening, listening: true, timeout: 30)
        log(.info, "\(context) wake accepted; starting Home Assistant Assist over ESPHome")
        if dot.earlySession == session, dot.earlySince.duration(to: .now) < .seconds(3) {
            for pcm in dot.earlyAudio { feed(pcm, to: turn) }
        }
        turn.deadline = Task { [weak self, weak turn] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, let turn, self.active === turn, !turn.audioAccepted else { return }
            self.log(.warning, "\(context) Home Assistant did not acknowledge the turn")
            self.cancelActive(reason: "timeout")
        }
    }

    private func receivedAudio(_ message: Data, from id: String, dot: Dot) {
        guard message.count > 7, message.count <= 5127, (message.count - 7).isMultiple(of: 2),
              message.first == 0x07 else { return }
        let session = message.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let pcm = Data(message.dropFirst(7))
        if let active, active.deviceID == id, active.session == session { feed(pcm, to: active); return }
        guard dot.lastSession != session else { return }
        if dot.earlySession != session || dot.earlySince.duration(to: .now) >= .seconds(3) {
            dot.earlySession = session
            dot.earlyAudio.removeAll()
            dot.earlySince = .now
        }
        if dot.earlyAudio.count < 24 { dot.earlyAudio.append(pcm) }
    }

    private func feed(_ pcm: Data, to turn: Turn) {
        guard turn.capturing, active === turn else { return }
        if turn.audioBytes == 0 { log(.info, "\(turn.deviceID) session=\(turn.session) microphone audio received (16 kHz mono PCM)") }
        turn.audioBytes += pcm.count
        if turn.audioAccepted {
            turn.assistant.sendAudio(pcm)
        } else if turn.pendingCapture.count < 160 {
            turn.pendingCapture.append(pcm)
        } else {
            log(.warning, "\(turn.deviceID) microphone buffer filled before Home Assistant could read it")
            cancelActive(reason: "audio_buffer_full")
            return
        }
        let seconds = Double(pcm.count) / 32000
        let level = Self.rms(pcm)
        turn.microphoneEnergy += level * level * Double(pcm.count)
        turn.loudestFrameRMS = max(turn.loudestFrameRMS, level)
        // Simple fallback when Assist does not produce an end-of-speech event.
        if level >= 0.006 {
            turn.speechSeconds += seconds
            turn.silenceSeconds = 0
        } else {
            turn.silenceSeconds += seconds
        }
        if (turn.speechSeconds >= 0.16 && turn.silenceSeconds >= 1.2)
            || (turn.speechSeconds < 0.16 && turn.silenceSeconds >= 5)
            || turn.audioBytes >= 25 * 32000 {
            finishCapture(turn, reason: "end_of_speech")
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

    private static func decibelsFS(_ rms: Double) -> String {
        rms > 0 ? String(format: "%.1f", 20 * log10(rms)) : "-inf"
    }

    private func finishCapture(_ turn: Turn, reason: String, notify: Bool = true) {
        guard active === turn, turn.capturing else { return }
        turn.capturing = false
        if let dot = dots[turn.deviceID] {
            if notify {
                dot.control.sendJSON(["type": "listen_close", "session": turn.session, "reason": reason])
            }
            dot.setRing(ringColors.thinking, timeout: 60)
        }
        if turn.audioAccepted { turn.assistant.sendAudio(end: true) }
        let duration = LogStore.seconds(Double(turn.audioBytes) / 32000)
        let meanRMS = turn.audioBytes > 0 ? (turn.microphoneEnergy / Double(turn.audioBytes)).squareRoot() : 0
        let levels = "mic_rms_dbfs=\(Self.decibelsFS(meanRMS)) mic_loudest_frame_dbfs=\(Self.decibelsFS(turn.loudestFrameRMS))"
        log(.info, "\(turn.deviceID) session=\(turn.session) capture ended (\(reason), \(duration), \(turn.audioBytes) bytes received) \(levels)")
    }

    private func handleVoice(_ peer: ESPHomeConnection, type: ESPHomeConnection.Message, message: ESPHomeProtobuf) {
        guard let turn = active, turn.assistant === peer else { return }
        switch type {
        case .voiceResponse:
            guard !turn.audioAccepted else { return }
            guard message.number(1) == 0, message.number(2) == 0 else {
                log(.warning, "\(turn.deviceID) Home Assistant rejected the ESPHome voice run")
                cancelActive(reason: "assist_rejected", abortPipeline: false)
                return
            }
            turn.audioAccepted = true
            log(.info, "\(turn.deviceID) session=\(turn.session) Home Assistant accepted API audio")
            let pending = turn.pendingCapture
            turn.pendingCapture.removeAll()
            for pcm in pending where active === turn { peer.sendAudio(pcm) }
            if active === turn, !turn.capturing { peer.sendAudio(end: true) }
            if active === turn { setReplyDeadline(for: turn, seconds: 60) }
        case .voiceEvent:
            switch message.number(1) {
            case 0: // Error.
                let code = message.assistErrorCode ?? "unavailable"
                log(.warning, "\(turn.deviceID) session=\(turn.session) Home Assistant Assist reported an error code=\(code)")
                cancelActive(reason: "assist_error", abortPipeline: false)
            case 2: // Run ended. The TTS stream can still be playing or about to start.
                finishCapture(turn, reason: "assist_end_of_speech")
                if !turn.expectsReply && !turn.receivingReply {
                    log(.info, "\(turn.deviceID) Assist completed without a spoken reply")
                    complete(turn)
                } else if !turn.receivingReply { setReplyDeadline(for: turn, seconds: 10) }
            case 4, 12: finishCapture(turn, reason: "assist_end_of_speech")
            case 8: turn.expectsReply = true // TTS generated.
            case 98: startReply(turn)
            case 99: finishReply(turn)
            default: break
            }
        case .voiceAudio:
            if let pcm = message.bytes(1), !pcm.isEmpty { receiveReply(pcm, for: turn) }
            if message.number(2) != 0 { finishReply(turn) }
        default: break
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
        let frameSize = 4096
        let frameDuration = Double(frameSize) / 96000
        var pending = Data()
        var index = 0
        var started: ContinuousClock.Instant?
        for await pcm in turn.reply {
            try Task.checkCancellation()
            pending.append(pcm)
            var offset = 0
            while pending.count - offset >= frameSize {
                if started == nil {
                    started = .now
                    log(.info, "\(turn.deviceID) session=\(turn.session) forwarding Home Assistant TTS to the Echo Dot")
                }
                if let started, index >= 25 {
                    try await Task.sleep(until: started.advanced(by: .seconds(Double(index - 24) * frameDuration)), clock: .continuous)
                }
                var frame = Data([0x02])
                frame.append(pending[offset..<(offset + frameSize)])
                turn.playbackOpen = true
                showReplyRing(for: turn)
                try await turn.socket.sendBinary(frame)
                index += 1
                offset += frameSize
            }
            pending = Data(pending.dropFirst(offset))
        }
        try Task.checkCancellation()
        if !pending.isEmpty {
            var frame = Data([0x02])
            frame.append(pending)
            frame.append(Data(count: frameSize - pending.count))
            turn.playbackOpen = true
            showReplyRing(for: turn)
            try await turn.socket.sendBinary(frame)
            index += 1
        }
        guard index > 0 else {
            log(.warning, "\(turn.deviceID) Home Assistant returned no playable TTS")
            turn.assistant.playbackFinished(success: false)
            return
        }
        turn.playbackOpen = false
        try await turn.socket.sendBinary(Data([0x03]))
        log(.info, "\(turn.deviceID) session=\(turn.session) reply audio sent (\(LogStore.seconds(Double(turn.replyBytes) / 96000)))")
        let drained = (started ?? .now).advanced(by: .seconds(Double(index) * frameDuration + 1))
        try await Task.sleep(until: max(drained, .now.advanced(by: .seconds(1))), clock: .continuous)
        if active === turn { turn.assistant.playbackFinished(success: true) }
    }

    private func showReplyRing(for turn: Turn) {
        guard active === turn, !turn.replyRingShown else { return }
        turn.replyRingShown = true
        dots[turn.deviceID]?.setRing(ringColors.replying, timeout: 120)
    }

    private func complete(_ turn: Turn) {
        guard active === turn else { return }
        turn.deadline?.cancel()
        dots[turn.deviceID]?.clearRing()
        active = nil
    }

    private func cancelActive(reason: String, abortPipeline: Bool = true) {
        guard let turn = active else { return }
        // Clear state first: a failed write can synchronously close the ESPHome peer.
        active = nil
        if let dot = dots[turn.deviceID] {
            if turn.capturing { dot.closeListen(session: turn.session, reason: reason) }
            else { dot.clearRing() }
        }
        log(.info, "\(turn.deviceID) session=\(turn.session) turn cancelled reason=\(reason)")
        turn.work?.cancel()
        if turn.playbackOpen { turn.socket.endPlayback() }
        turn.deadline?.cancel()
        turn.replyInput.finish()
        if abortPipeline { turn.assistant.requestVoice(start: false) }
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
            dots.removeValue(forKey: id)
            onWakeUploadAvailability?(id, false)
            dot.control.close()
            dot.audio?.close()
            log(.info, "\(id) disconnected")
        }
    }
}
