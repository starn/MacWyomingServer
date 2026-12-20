import Foundation
import Network
import WyomingKit

@MainActor
final class ESPHomeSatellite {
    let configuration: ESPHomeSatelliteConfiguration
    private let listener: NWListener
    private let discovery: ESPHomeDiscovery
    private var peers: [ObjectIdentifier: ESPHomeConnection] = [:]
    private(set) var assistant: ESPHomeConnection?
    private var mediaStatus = ESPHomeMediaPlayer.Status()
    private var voiceInteraction = false
    var hasAPIConnection: Bool { peers.values.contains { $0.isAPIConnected } }
    private var stopping = false
    private let log: (LogEntry.Level, String) -> Void
    var onMediaCommand: ((ESPHomeMediaPlayer.Command) -> Void)?
    var onVoiceMessage: ((ESPHomeConnection, ESPHomeConnection.Message, ESPHomeProtobuf) -> Void)?
    var onAssistantLost: ((ESPHomeConnection) -> Void)?

    init(configuration: ESPHomeSatelliteConfiguration, log: @escaping (LogEntry.Level, String) -> Void) throws {
        self.configuration = configuration
        self.log = log
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        guard let port = NWEndpoint.Port(rawValue: configuration.port) else { throw EchoMuseFailure("Invalid ESPHome port.") }
        listener = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: port)
        discovery = ESPHomeDiscovery(configuration: configuration, log: log)
    }

    func start() {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopping else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.stopping else { return }
                switch state {
                case .ready:
                    let port = self.configuration.port
                    let hosts = LocalAddresses.current().map(\.address)
                    if hosts.isEmpty {
                        self.log(.info, "ESPHome satellite listening on port \(port); no active IPv4 address")
                    } else {
                        self.log(.info, "Home Assistant setup · Controller host \(hosts.joined(separator: ", ")) · port \(port)")
                    }
                    self.discovery.start()
                case .failed(let error):
                    self.discovery.stop()
                    self.log(.error, "ESPHome port \(self.configuration.port) failed: \(error.localizedDescription)")
                default: break
                }
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        stopping = true
        discovery.stop()
        listener.cancel()
        for peer in Array(peers.values) { peer.close() }
    }

    func setVoiceInteraction(_ active: Bool) {
        guard voiceInteraction != active else { return }
        voiceInteraction = active
        for peer in Array(peers.values) { peer.setVoiceInteraction(active) }
    }

    func setMediaStatus(_ status: ESPHomeMediaPlayer.Status) {
        mediaStatus = status
        for peer in Array(peers.values) { peer.setMediaStatus(status) }
    }

    private func accept(_ connection: NWConnection) {
        guard peers.count < 8 else {
            connection.cancel()
            return
        }
        guard case .hostPort(let host, _) = connection.endpoint,
              let ip = NetworkAddressPolicy.parse(String(describing: host)),
              NetworkAddressPolicy().allows(addressBytes: ip) else {
            log(.warning, "ESPHome TCP connection refused by local network policy")
            connection.cancel()
            return
        }
        let peer = ESPHomeConnection(connection: connection, configuration: configuration, log: log)
        peer.setVoiceInteraction(voiceInteraction)
        peer.setMediaStatus(mediaStatus)
        peer.onMediaCommand = { [weak self] command in self?.onMediaCommand?(command) }
        peers[ObjectIdentifier(peer)] = peer
        peer.onSubscribe = { [weak self] peer, enabled in
            guard let self else { return }
            if enabled {
                guard self.assistant == nil || self.assistant === peer else { peer.close(); return }
                if self.assistant == nil {
                    self.assistant = peer
                    self.log(.info, "Home Assistant subscribed to voice")
                }
            } else if self.assistant === peer {
                self.log(.info, "ESPHome voice subscription removed by client")
                self.removeAssistant(peer)
            }
        }
        peer.onVoiceMessage = { [weak self] peer, type, message in
            guard let self, self.assistant === peer else { return }
            self.onVoiceMessage?(peer, type, message)
        }
        peer.onClose = { [weak self] peer in
            guard let self else { return }
            self.peers.removeValue(forKey: ObjectIdentifier(peer))
            if self.assistant === peer { self.removeAssistant(peer) }
        }
        peer.start()
    }

    private func removeAssistant(_ peer: ESPHomeConnection) {
        assistant = nil
        log(.info, "Home Assistant voice connection closed")
        onAssistantLost?(peer)
    }
}

@MainActor
final class ESPHomeConnection {
    // API 1.14 uses DeviceInfoResponse for voice capabilities.
    static let version = "2026.11.0"

    enum Message: UInt16 {
        case helloRequest = 1, helloResponse = 2, authenticationRequest = 3, authenticationResponse = 4
        case disconnectRequest = 5, disconnectResponse = 6, pingRequest = 7, pingResponse = 8
        case deviceInfoRequest = 9, deviceInfoResponse = 10
        case listEntitiesRequest = 11, listBinarySensor = 12, listEntitiesDone = 19
        case subscribeStates = 20, binarySensorState = 21
        case listMediaPlayer = 63, mediaPlayerState = 64, mediaPlayerCommand = 65
        case subscribeVoice = 89, voiceRequest = 90, voiceResponse = 91, voiceEvent = 92
        case voiceAudio = 106, voiceAnnounceFinished = 120
        case voiceConfigurationRequest = 121, voiceConfigurationResponse = 122
    }

    private enum Stage { case clientHello, handshake, hello, connected }
    private var stage = Stage.clientHello
    private var plaintext = false
    private let connection: NWConnection
    private let configuration: ESPHomeSatelliteConfiguration
    private let maxQueuedBytes = 2 * 1024 * 1024
    private var input = Data()
    private var pendingBytes = 0
    private var handshake: ESPHomeNoise?
    private var sender: ESPHomeNoise.Cipher?
    private var receiver: ESPHomeNoise.Cipher?
    private var watchdog: Task<Void, Never>?
    private var receivedAt = ContinuousClock.now
    private var open = true
    private var closing = false
    private var subscribedToStates = false
    private var mediaStatus = ESPHomeMediaPlayer.Status()
    private var voiceInteraction = false
    private let log: (LogEntry.Level, String) -> Void
    var isAPIConnected: Bool { open && !closing && stage == .connected }

    var onMediaCommand: ((ESPHomeMediaPlayer.Command) -> Void)?
    var onSubscribe: ((ESPHomeConnection, Bool) -> Void)?
    var onVoiceMessage: ((ESPHomeConnection, Message, ESPHomeProtobuf) -> Void)?
    var onClose: ((ESPHomeConnection) -> Void)?

    init(connection: NWConnection, configuration: ESPHomeSatelliteConfiguration,
         log: @escaping (LogEntry.Level, String) -> Void) {
        self.connection = connection
        self.configuration = configuration
        self.log = log
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.open else { return }
                switch state {
                case .ready: self.receive()
                case .failed, .cancelled: self.close()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard let self, !Task.isCancelled else { return }
                let elapsed = self.receivedAt.duration(to: .now)
                if self.stage != .connected {
                    self.log(.warning, "ESPHome API handshake timed out")
                    self.close()
                    return
                }
                if elapsed >= .seconds(90) { self.close(); return }
                if elapsed >= .seconds(60) { self.send(.pingRequest) }
            }
        }
    }

    func close() {
        guard open else { return }
        open = false
        watchdog?.cancel()
        connection.cancel()
        onClose?(self)
    }

    func setVoiceInteraction(_ active: Bool) {
        guard voiceInteraction != active else { return }
        voiceInteraction = active
        if subscribedToStates { send(.binarySensorState, ESPHomeVoiceInteractionSensor.state(active)) }
    }

    func setMediaStatus(_ status: ESPHomeMediaPlayer.Status) {
        guard mediaStatus != status else { return }
        mediaStatus = status
        if subscribedToStates { send(.mediaPlayerState, status.payload) }
    }

    func requestVoice(start: Bool) {
        var payload = ESPHomeProtobuf()
        payload.number(1, start ? 1 : 0)
        if start {
            // VoiceAssistantRequest.audio_settings (4): volume_multiplier (3) = 1.0, ESPHome's default.
            // Home Assistant 2026.12+ multiplies microphone audio by this value; unset decodes as 0.0 (silence).
            var audioSettings = ESPHomeProtobuf()
            audioSettings.fixed32(3, Float(1).bitPattern)
            payload.bytes(4, audioSettings.encoded)
        }
        send(.voiceRequest, payload)
    }

    func sendAudio(_ data: Data = Data(), end: Bool = false) {
        var payload = ESPHomeProtobuf()
        payload.bytes(1, data)
        payload.number(2, end ? 1 : 0)
        send(.voiceAudio, payload)
    }

    func playbackFinished(success: Bool) {
        var payload = ESPHomeProtobuf()
        payload.number(1, success ? 1 : 0)
        send(.voiceAnnounceFinished, payload)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.open, !self.closing else { return }
                do {
                    if let data { self.input.append(data) }
                    try self.consume()
                    if self.closing { return }
                    if complete || error != nil { self.close() }
                    if self.open { self.receive() }
                } catch {
                    self.log(.warning, "ESPHome API closed after a protocol error (stage=\(self.stage))")
                    self.close()
                }
            }
        }
    }

    private func consume() throws {
        while open, !closing, input.count >= 3 {
            let start = input.startIndex
            if stage == .clientHello, input[start] == 0 {
                plaintext = true
                stage = .hello
            }
            if plaintext {
                guard try consumePlaintextFrame() else { return }
                continue
            }
            guard input[start] == 1 else { throw EchoMuseFailure("Invalid ESPHome Noise frame.") }
            let length = Int(input[start + 1]) << 8 | Int(input[start + 2])
            guard input.count >= length + 3 else { return }
            let end = start + 3 + length
            let frame = Data(input[(start + 3)..<end])
            input.removeSubrange(..<end)
            receivedAt = .now
            try handle(frame)
        }
    }

    private func consumePlaintextFrame() throws -> Bool {
        let start = input.startIndex
        guard input[start] == 0 else { throw EchoMuseFailure("Invalid ESPHome plaintext frame.") }
        var position = start + 1
        guard let length = try readPlaintextVarint(position: &position),
              let type = try readPlaintextVarint(position: &position) else { return false }
        guard length <= Int(UInt16.max), let messageType = UInt16(exactly: type) else {
            throw EchoMuseFailure("Oversized ESPHome plaintext frame.")
        }
        guard input.endIndex - position >= length else { return false }
        let end = position + length
        let payload = Data(input[position..<end])
        input.removeSubrange(..<end)
        receivedAt = .now
        try handleMessage(messageType, payload: payload)
        return true
    }

    private func readPlaintextVarint(position: inout Int) throws -> Int? {
        var value = 0
        for shift in stride(from: 0, through: 14, by: 7) {
            guard position < input.endIndex else { return nil }
            let byte = input[position]
            position += 1
            value |= Int(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return value }
        }
        throw EchoMuseFailure("Invalid ESPHome frame varint.")
    }

    private static func plaintextVarint(_ number: Int) -> [UInt8] {
        var number = number
        var bytes: [UInt8] = []
        while number >= 128 {
            bytes.append(UInt8(number & 0x7f) | 0x80)
            number >>= 7
        }
        bytes.append(UInt8(number))
        return bytes
    }

    private func handle(_ frame: Data) throws {
        switch stage {
        case .clientHello:
            guard frame.count <= 256 else { throw EchoMuseFailure("Invalid ESPHome client hello.") }
            handshake = ESPHomeNoise(clientHello: frame, psk: configuration.key)
            stage = .handshake
            var hello = Data([1])
            hello.append(contentsOf: configuration.nodeName.utf8)
            hello.append(0)
            hello.append(contentsOf: configuration.mac.utf8)
            hello.append(0)
            write(hello)
        case .handshake:
            do {
                guard frame.first == 0, let result = try handshake?.respond(to: Data(frame.dropFirst())) else {
                    throw EchoMuseFailure("Invalid ESPHome handshake.")
                }
                sender = result.send
                receiver = result.receive
                handshake = nil
                stage = .hello
                write(Data([0]) + result.reply)
            } catch {
                log(.warning, "ESPHome API Noise handshake rejected")
                closing = true
                write(Data([1]) + Data("Handshake MAC failure".utf8), closeAfter: true)
            }
        case .hello, .connected:
            guard let packet = try receiver?.open(frame), packet.count >= 4 else {
                throw EchoMuseFailure("Invalid ESPHome message.")
            }
            let type = UInt16(packet[0]) << 8 | UInt16(packet[1])
            let length = Int(packet[2]) << 8 | Int(packet[3])
            guard length == packet.count - 4 else { throw EchoMuseFailure("Invalid ESPHome message length.") }
            try handleMessage(type, payload: Data(packet.dropFirst(4)))
        }
    }

    private func handleMessage(_ type: UInt16, payload: Data) throws {
        if let type = Message(rawValue: type) {
            try handle(type, payload: ESPHomeProtobuf(decoding: payload))
        } else if stage == .hello {
            throw EchoMuseFailure("Expected ESPHome hello.")
        }
    }

    private func handle(_ type: Message, payload: ESPHomeProtobuf) throws {
        if stage == .hello {
            guard type == .helloRequest, payload.number(2) == 1 else {
                throw EchoMuseFailure("Incompatible ESPHome API version.")
            }
            var hello = ESPHomeProtobuf()
            hello.number(1, 1)
            hello.number(2, 14)
            hello.string(3, "Wyoming Server")
            hello.string(4, configuration.nodeName)
            stage = .connected
            send(.helloResponse, hello)
            if isAPIConnected {
                log(.info, "ESPHome API connected (\(plaintext ? "plaintext" : "Noise"))")
            }
            return
        }
        switch type {
        case .authenticationRequest: send(.authenticationResponse)
        case .disconnectRequest:
            send(.disconnectResponse, closeAfter: true)
        case .pingRequest: send(.pingResponse)
        case .deviceInfoRequest:
            var info = ESPHomeProtobuf()
            info.string(2, configuration.nodeName)
            info.string(3, configuration.mac)
            info.string(4, Self.version)
            info.string(6, "Echo Dot")
            info.string(8, "Wyoming Server.EchoMuse")
            info.string(9, "1.0.0")
            info.string(12, "EchoMuse")
            info.string(13, configuration.displayName)
            info.number(14, 2)
            info.number(17, 7) // VOICE_ASSISTANT | SPEAKER | API_AUDIO
            if !plaintext { info.number(19, 1) } // Preserve existing encrypted entries.
            send(.deviceInfoResponse, info)
            log(.info, "ESPHome device info sent (voice and API audio advertised)")
        case .listEntitiesRequest:
            send(.listBinarySensor, ESPHomeVoiceInteractionSensor.info())
            send(.listMediaPlayer, ESPHomeMediaPlayer.info())
            send(.listEntitiesDone)
            log(.info, "ESPHome entity list sent (voice interaction and speaker)")
        case .subscribeStates:
            subscribedToStates = true
            send(.mediaPlayerState, mediaStatus.payload)
            send(.binarySensorState, ESPHomeVoiceInteractionSensor.state(voiceInteraction))
        case .mediaPlayerCommand:
            do { onMediaCommand?(try ESPHomeMediaPlayer.Command(payload)) }
            catch { log(.warning, "ESPHome media command rejected: \(error.localizedDescription)") }
        case .subscribeVoice:
            let subscribe = payload.number(1) != 0
            let flags = payload.number(2)
            // ESPHome defines API_AUDIO at bit 0. aioesphomeapi sends
            // VoiceAssistantFeature.API_AUDIO's bit 2 in the subscription.
            let apiAudio = flags & 0b101 != 0
            if subscribe && !apiAudio {
                log(.warning, "ESPHome voice subscription declined (API audio flag missing, flags=\(flags))")
            }
            onSubscribe?(self, subscribe && apiAudio)
        case .voiceConfigurationRequest:
            // Wake words are managed by the Dot. No models can be configured via ESPHome.
            send(.voiceConfigurationResponse)
        case .voiceResponse, .voiceEvent, .voiceAudio: onVoiceMessage?(self, type, payload)
        default: break
        }
    }

    private func send(_ type: Message, _ payload: ESPHomeProtobuf = ESPHomeProtobuf(), closeAfter: Bool = false) {
        guard open, !closing else { return }
        if plaintext {
            if closeAfter { closing = true }
            var frame = Data([0] + Self.plaintextVarint(payload.encoded.count) + Self.plaintextVarint(Int(type.rawValue)))
            frame.append(payload.encoded)
            writeFrame(frame, closeAfter: closeAfter)
            return
        }
        do {
            var data = Data(ESPHomeNoise.bigEndian(type.rawValue))
            data.append(contentsOf: ESPHomeNoise.bigEndian(UInt16(payload.encoded.count)))
            data.append(payload.encoded)
            guard let encrypted = try sender?.seal(data) else { throw EchoMuseFailure("ESPHome link is not ready.") }
            if closeAfter { closing = true }
            write(encrypted, closeAfter: closeAfter)
        } catch { close() }
    }

    private func write(_ data: Data, closeAfter: Bool = false) {
        var frame = Data([1] + ESPHomeNoise.bigEndian(UInt16(data.count)))
        frame.append(data)
        writeFrame(frame, closeAfter: closeAfter)
    }

    private func writeFrame(_ frame: Data, closeAfter: Bool) {
        guard pendingBytes + frame.count <= maxQueuedBytes else { close(); return }
        let bytes = frame.count
        pendingBytes += bytes
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.pendingBytes -= bytes
                if error != nil || closeAfter { self.close() }
            }
        })
    }
}

/// The key is stable across launches. ESPHome scopes it to each satellite.
enum ESPHomeVoiceInteractionSensor {
    private static let key: UInt32 = 0x574F594D

    static func info() -> ESPHomeProtobuf {
        var payload = ESPHomeProtobuf()
        payload.string(1, "wyoming_voice_interaction")
        payload.fixed32(2, key)
        payload.string(3, "Wyoming voice interaction")
        payload.string(8, "mdi:microphone")
        return payload
    }

    static func state(_ active: Bool) -> ESPHomeProtobuf {
        var payload = ESPHomeProtobuf()
        payload.fixed32(1, key)
        payload.number(2, active ? 1 : 0)
        return payload
    }
}
