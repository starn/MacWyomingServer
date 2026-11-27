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
    private final class Dot {
        let control: EchoMuseSocket
        var audio: EchoMuseSocket?
        var listenState = "unknown"
        var lastSession: UInt32?
        var earlySession: UInt32?
        var earlyAudio: [Data] = []
        var earlySince = ContinuousClock.now

        init(control: EchoMuseSocket) { self.control = control }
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
        var replyBytes = 0
        var speechSeconds = 0.0
        var silenceSeconds = 0.0
        var audioBytes = 0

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
    private var satellites: [String: ESPHomeSatellite] = [:]
    private let log: (LogEntry.Level, String) -> Void
    private let state: (Result<UInt16, Error>) -> Void
    enum DiscoveryDecision: String { case pending, refused, approved }

    var onDiscovery: ((DiscoveredEchoDot, String?) -> DiscoveryDecision)?
    var onRegistered: ((DiscoveredEchoDot, Bool) -> Void)?
    private let listener: NWListener
    private let discovery: NetService
    private var sockets: [ObjectIdentifier: EchoMuseSocket] = [:]
    private var dots: [String: Dot] = [:]
    private var active: Turn?
    private var stopping = false
    private var lastRejectedAt: ContinuousClock.Instant?

    init(configuration: EchoMuseConfiguration, log: @escaping (LogEntry.Level, String) -> Void,
         state: @escaping (Result<UInt16, Error>) -> Void) throws {
        self.configuration = configuration
        link = configuration.link
        bannedIDs = configuration.bannedIDs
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
        if path == .data, opcode == .binary, let dot = dots[id], dot.audio === socket {
            receivedAudio(payload, from: id, dot: dot)
            return
        }
        guard opcode == .text, let message = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            socket.close()
            return
        }
        if path == .data {
            guard let dot = dots[id], dot.control.address == socket.address,
                  message["type"] as? String == "identify",
                  message["device_id"] as? String == nil || message["device_id"] as? String == id else {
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
            dots[id] = Dot(control: socket)
            socket.sendJSON(["type": "ack", "device_id": id, "features": ["listen_session"]])
            socket.sendJSON(["type": "config", "owwOnDevice": "on", "wakeWordEnabled": true, "bargeInEnabled": false])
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
            if dot.listenState == "local" {
                log(.info, "\(id) wake word ready on the Echo Dot")
            } else if dot.listenState == "degraded" {
                log(.warning, "\(id) could not start local wake detection; check the wake model on the Dot")
            }
        case "oww_wake":
            guard let session = Self.sessionID(message) else { return }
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
        guard active == nil, dot.listenState == "local", let audio = dot.audio,
              let assistant = satellites[id]?.assistant else {
            dot.control.sendJSON(["type": "listen_close", "session": session, "reason": "busy_or_unavailable"])
            log(.info, "\(id) wake declined (busy, Echo audio unavailable, or Home Assistant not connected)")
            return
        }
        let turn = Turn(deviceID: id, session: session, socket: audio, assistant: assistant)
        active = turn
        assistant.requestVoice(start: true)
        guard active === turn else { return }
        dot.control.sendJSON(["type": "listen_ack", "session": session])
        log(.info, "\(id) wake accepted; starting Home Assistant Assist over ESPHome")
        if dot.earlySession == session, dot.earlySince.duration(to: .now) < .seconds(3) {
            for pcm in dot.earlyAudio { feed(pcm, to: turn) }
        }
        turn.deadline = Task { [weak self, weak turn] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, let turn, self.active === turn, !turn.audioAccepted else { return }
            self.log(.warning, "\(id) Home Assistant did not acknowledge the turn")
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
        if turn.audioBytes == 0 { log(.info, "\(turn.deviceID) microphone audio received (16 kHz mono PCM)") }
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
        // Simple fallback when Assist does not produce an end-of-speech event.
        if Self.rms(pcm) >= 0.006 {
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

    private func finishCapture(_ turn: Turn, reason: String, notify: Bool = true) {
        guard active === turn, turn.capturing else { return }
        turn.capturing = false
        if notify {
            dots[turn.deviceID]?.control.sendJSON(["type": "listen_close", "session": turn.session, "reason": reason])
        }
        if turn.audioAccepted { turn.assistant.sendAudio(end: true) }
        let duration = LogStore.seconds(Double(turn.audioBytes) / 32000)
        log(.info, "\(turn.deviceID) capture ended (\(duration), \(turn.audioBytes) bytes received)")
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
            let pending = turn.pendingCapture
            turn.pendingCapture.removeAll()
            for pcm in pending where active === turn { peer.sendAudio(pcm) }
            if active === turn, !turn.capturing { peer.sendAudio(end: true) }
            if active === turn { setReplyDeadline(for: turn, seconds: 60) }
        case .voiceEvent:
            switch message.number(1) {
            case 0: // Error.
                log(.warning, "\(turn.deviceID) Home Assistant Assist reported an error")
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
                    log(.info, "\(turn.deviceID) forwarding Home Assistant TTS to the Echo Dot")
                }
                if let started, index >= 25 {
                    try await Task.sleep(until: started.advanced(by: .seconds(Double(index - 24) * frameDuration)), clock: .continuous)
                }
                var frame = Data([0x02])
                frame.append(pending[offset..<(offset + frameSize)])
                turn.playbackOpen = true
                try await turn.socket.sendAudio(frame)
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
            try await turn.socket.sendAudio(frame)
            index += 1
        }
        guard index > 0 else {
            log(.warning, "\(turn.deviceID) Home Assistant returned no playable TTS")
            turn.assistant.playbackFinished(success: false)
            return
        }
        turn.playbackOpen = false
        try await turn.socket.sendAudio(Data([0x03]))
        log(.info, "\(turn.deviceID) reply audio sent (\(LogStore.seconds(Double(turn.replyBytes) / 96000)))")
        let drained = (started ?? .now).advanced(by: .seconds(Double(index) * frameDuration + 1))
        try await Task.sleep(until: max(drained, .now.advanced(by: .seconds(1))), clock: .continuous)
        if active === turn { turn.assistant.playbackFinished(success: true) }
    }

    private func complete(_ turn: Turn) {
        guard active === turn else { return }
        turn.deadline?.cancel()
        active = nil
    }

    private func cancelActive(reason: String, abortPipeline: Bool = true) {
        guard let turn = active else { return }
        // Clear state first: a failed write can synchronously close the ESPHome peer.
        active = nil
        if turn.capturing {
            dots[turn.deviceID]?.control.sendJSON(["type": "listen_close", "session": turn.session, "reason": reason])
        }
        turn.work?.cancel()
        if turn.playbackOpen { turn.socket.endPlayback() }
        turn.deadline?.cancel()
        turn.replyInput.finish()
        if abortPipeline { turn.assistant.requestVoice(start: false) }
    }

    private func disconnected(_ socket: EchoMuseSocket) {
        sockets.removeValue(forKey: ObjectIdentifier(socket))
        guard let id = socket.deviceID, let dot = dots[id] else { return }
        if dot.control === socket || dot.audio === socket {
            if active?.deviceID == id { cancelActive(reason: "echo_disconnected") }
            dots.removeValue(forKey: id)
            dot.control.close()
            dot.audio?.close()
            log(.info, "\(id) disconnected")
        }
    }
}
