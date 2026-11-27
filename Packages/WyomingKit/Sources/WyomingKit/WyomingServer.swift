#if canImport(Network)
import Foundation
import Network

/// Serveur Wyoming TCP mono-port (STT + TTS) basé sur `NWListener`, dans le processus de l'app.
///
/// - Une connexion = une `WyomingSessionHandler` ; les connexions sont traitées en parallèle.
/// - `stop()` ferme l'écoute puis toutes les sessions ouvertes (transcriptions annulées).
public final class WyomingServer: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Port TCP ; 0 = port éphémère choisi par le système (tests).
        public var port: UInt16
        public var addressPolicy: NetworkAddressPolicy
        public var maxConnections: Int
        /// Fermeture d'une connexion sans activité (s).
        public var idleTimeout: TimeInterval
        public var decoderLimits: WyomingLimits
        public var sessionLimits: SessionLimits

        public init(
            port: UInt16 = 10_300,
            addressPolicy: NetworkAddressPolicy = NetworkAddressPolicy(),
            maxConnections: Int = 16,
            idleTimeout: TimeInterval = 60,
            decoderLimits: WyomingLimits = WyomingLimits(),
            sessionLimits: SessionLimits = SessionLimits()
        ) {
            self.port = port
            self.addressPolicy = addressPolicy
            self.maxConnections = maxConnections
            self.idleTimeout = idleTimeout
            self.decoderLimits = decoderLimits
            self.sessionLimits = sessionLimits
        }
    }

    public enum ServerError: Error, Equatable, Sendable, LocalizedError {
        case alreadyRunning
        case invalidPort(UInt16)
        case portInUse(UInt16)
        case permissionDenied(UInt16)
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .alreadyRunning: return "The server is already running."
            case .invalidPort(let p): return "Invalid port \(p)."
            case .portInUse(let p):
                return "Port \(p) is already in use by another application. Choose another port in Settings."
            case .permissionDenied(let p): return "Permission denied for port \(p)."
            case .failed(let message): return "Server failure: \(message)"
            }
        }
    }

    public enum Event: Sendable {
        /// Le serveur s'est arrêté de lui-même après avoir démarré.
        case failed(ServerError)
        case connectionCountChanged(Int)
    }

    public let configuration: Configuration
    private let stt: any SpeechToTextEngine
    private let tts: any TextToSpeechEngine
    private let describer: any ServiceDescriptionProvider
    private let eventHandler: (@Sendable (Event) -> Void)?
    private let logger: WyomingLogger?

    private let queue = DispatchQueue(label: "wyoming.server")
    private var listener: NWListener?
    private var connections: [UUID: WyomingServerConnection] = [:]

    public init(
        configuration: Configuration,
        stt: any SpeechToTextEngine,
        tts: any TextToSpeechEngine,
        describer: any ServiceDescriptionProvider,
        eventHandler: (@Sendable (Event) -> Void)? = nil,
        logger: WyomingLogger? = nil
    ) {
        self.configuration = configuration
        self.stt = stt
        self.tts = tts
        self.describer = describer
        self.eventHandler = eventHandler
        self.logger = logger
    }

    /// Nombre de sessions ouvertes.
    public var activeConnectionCount: Int {
        queue.sync { connections.count }
    }

    /// Démarre l'écoute et attend qu'elle soit prête. Retourne le port effectivement ouvert.
    @discardableResult
    public func start() async throws -> UInt16 {
        let port = configuration.port
        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let p = NWEndpoint.Port(rawValue: port) {
            nwPort = p
        } else {
            throw ServerError.invalidPort(port)
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters, on: nwPort)
        } catch let error as NWError {
            throw Self.map(error, port: port)
        }

        try queue.sync {
            if listener != nil { throw ServerError.alreadyRunning }
            listener = newListener
        }

        let once = ResumeOnce<UInt16>()
        return try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    once.resume(returning: newListener?.port?.rawValue ?? port)
                case .failed(let error), .waiting(let error):
                    let mapped = Self.map(error, port: port)
                    newListener?.cancel()
                    let wasRunning = !once.resume(throwing: mapped)
                    // Ce rappel s'exécute déjà sur `queue`.
                    if self.listener === newListener { self.listener = nil }
                    if wasRunning {
                        self.closeAllConnectionsOnQueue()
                        self.eventHandler?(.failed(mapped))
                    }
                case .cancelled:
                    once.resume(throwing: ServerError.failed("listener cancelled"))
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            newListener.start(queue: queue)
        }
    }

    /// Ferme l'écoute et toutes les sessions ouvertes, puis attend leur fermeture.
    public func stop() async {
        let (currentListener, open): (NWListener?, [WyomingServerConnection]) = queue.sync {
            let l = listener
            listener = nil
            let c = Array(connections.values)
            connections.removeAll()
            return (l, c)
        }
        currentListener?.cancel()
        for connection in open {
            await connection.shutdown()
        }
        if !open.isEmpty { eventHandler?(.connectionCountChanged(0)) }
    }

    // MARK: - Connexions

    private func accept(_ nwConnection: NWConnection) {
        // Appelé sur `queue`.
        guard listener != nil else {
            nwConnection.cancel()
            return
        }
        let address = Self.addressText(nwConnection.endpoint)
        if let bytes = Self.addressBytes(nwConnection.endpoint),
            !configuration.addressPolicy.allows(addressBytes: bytes)
        {
            logger?(.clientRejected(address: address, reason: "address not allowed"))
            nwConnection.cancel()
            return
        }
        guard connections.count < configuration.maxConnections else {
            logger?(.clientRejected(address: address, reason: "too many connections"))
            nwConnection.cancel()
            return
        }
        let connection = WyomingServerConnection(
            connection: nwConnection,
            configuration: configuration,
            stt: stt,
            tts: tts,
            describer: describer,
            logger: logger,
            address: address,
            onClose: { [weak self] id in
                guard let self else { return }
                self.queue.async {
                    if self.connections.removeValue(forKey: id) != nil {
                        self.eventHandler?(.connectionCountChanged(self.connections.count))
                    }
                }
            })
        connections[connection.id] = connection
        eventHandler?(.connectionCountChanged(connections.count))
        connection.start()
    }

    /// À appeler depuis `queue`.
    private func closeAllConnectionsOnQueue() {
        let open = Array(connections.values)
        connections.removeAll()
        for connection in open { connection.close() }
        if !open.isEmpty { eventHandler?(.connectionCountChanged(0)) }
    }

    static func addressText(_ endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint {
            switch host {
            case .ipv4(let address): return "\(address)"
            case .ipv6(let address): return "\(address)"
            case .name(let name, _): return name
            @unknown default: return "\(host)"
            }
        }
        return "\(endpoint)"
    }

    static func addressBytes(_ endpoint: NWEndpoint) -> [UInt8]? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return [UInt8](address.rawValue)
        case .ipv6(let address): return [UInt8](address.rawValue)
        default: return nil
        }
    }

    static func map(_ error: NWError, port: UInt16) -> ServerError {
        if case .posix(let code) = error {
            switch code {
            case .EADDRINUSE: return .portInUse(port)
            case .EACCES, .EPERM: return .permissionDenied(port)
            default: break
            }
        }
        return .failed(error.debugDescription)
    }
}

// MARK: - Connexion

final class WyomingServerConnection: @unchecked Sendable {
    let id = UUID()
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let idleTimeout: TimeInterval
    private let onClose: @Sendable (UUID) -> Void
    private let logger: WyomingLogger?
    private let address: String
    private var decoder: WyomingDecoder
    private let stream: AsyncStream<InboundItem>
    private let continuation: AsyncStream<InboundItem>.Continuation
    private var handler: WyomingSessionHandler!
    private var processing: Task<Void, Never>?
    private var idleTimer: DispatchSourceTimer?
    private var closed = false
    private let activityLock = NSLock()
    private var lastActivity = Date()

    init(
        connection: NWConnection,
        configuration: WyomingServer.Configuration,
        stt: any SpeechToTextEngine,
        tts: any TextToSpeechEngine,
        describer: any ServiceDescriptionProvider,
        logger: WyomingLogger?,
        address: String,
        onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.connection = connection
        self.logger = logger
        self.address = address
        self.queue = DispatchQueue(label: "wyoming.connection")
        self.idleTimeout = configuration.idleTimeout
        self.onClose = onClose
        self.decoder = WyomingDecoder(limits: configuration.decoderLimits)
        let pair = AsyncStream.makeStream(of: InboundItem.self)
        self.stream = pair.stream
        self.continuation = pair.continuation
        handler = WyomingSessionHandler(
            stt: stt, tts: tts, describer: describer, limits: configuration.sessionLimits,
            logger: logger,
            send: { [weak self] data in
                guard let self else { throw CancellationError() }
                try await self.write(data)
            })
    }

    func start() {
        logger?(.clientConnected(address: address))
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled, .waiting:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)

        let handler = self.handler!
        let stream = self.stream
        processing = Task { [weak self] in
            for await item in stream {
                if await handler.handle(item) == false { break }
            }
            self?.close()
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = max(1.0, min(5.0, idleTimeout / 2))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastActivitySnapshot()) > self.idleTimeout {
                self.close()
            }
        }
        idleTimer = timer
        timer.resume()

        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.touch()
                do {
                    for event in try self.decoder.append(data) {
                        self.continuation.yield(.event(event))
                    }
                } catch let protocolError as WyomingProtocolError {
                    self.continuation.yield(.protocolError(protocolError))
                    self.continuation.finish()
                    return
                } catch {
                    self.close()
                    return
                }
            }
            if isComplete {
                // Demi-fermeture : on termine les événements déjà reçus, puis on ferme.
                self.continuation.finish()
                return
            }
            if error != nil {
                self.close()
                return
            }
            self.receive()
        }
    }

    private func write(_ data: Data) async throws {
        touch()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    c.resume(throwing: error)
                } else {
                    c.resume()
                }
            })
        }
    }

    private func touch() {
        activityLock.lock()
        lastActivity = Date()
        activityLock.unlock()
    }

    private func lastActivitySnapshot() -> Date {
        activityLock.lock()
        defer { activityLock.unlock() }
        return lastActivity
    }

    /// Fermeture immédiate (idempotente) : transport, tâche de traitement et session.
    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            idleTimer?.cancel()
            idleTimer = nil
            continuation.finish()
            processing?.cancel()
            connection.cancel()
            let handler = self.handler!
            let onClose = self.onClose
            let id = self.id
            logger?(.clientDisconnected(address: address))
            Task {
                await handler.close()
                onClose(id)
            }
        }
    }

    /// Ferme et attend l'abandon de la session (utilisé par `WyomingServer.stop()`).
    func shutdown() async {
        close()
        await handler.close()
        if let processing { await processing.value }
    }
}

/// Garantit une seule reprise d'une continuation partagée entre plusieurs rappels.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var done = false

    func set(_ c: CheckedContinuation<T, Error>) {
        lock.lock()
        continuation = c
        lock.unlock()
    }

    /// Retourne `true` si cet appel a effectivement repris la continuation.
    @discardableResult
    func resume(returning value: T) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !done, let c = continuation else { return false }
        done = true
        continuation = nil
        c.resume(returning: value)
        return true
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !done, let c = continuation else { return false }
        done = true
        continuation = nil
        c.resume(throwing: error)
        return true
    }
}
#endif
