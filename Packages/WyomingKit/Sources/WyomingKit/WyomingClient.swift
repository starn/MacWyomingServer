#if canImport(Network)
import Foundation
import Network

public enum WyomingClientError: Error, Equatable, LocalizedError {
    case connectionFailed(String)
    case closed
    case timeout
    case server(code: String, message: String)
    case unexpected(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let reason): return "Could not connect to the Wyoming server: \(reason)"
        case .closed: return "The Wyoming server closed the connection."
        case .timeout: return "The Wyoming server did not answer in time."
        case .server(let code, let message): return "Wyoming server error [\(code)]: \(message)"
        case .unexpected(let message): return "Unexpected Wyoming reply: \(message)"
        }
    }
}

/// Minimal Wyoming TCP client, behaving like Home Assistant's Wyoming integration.
/// Used by the app's end-to-end test and by the tests.
public final class WyomingClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "wyoming.client")
    private var decoder = WyomingDecoder()
    private var pending: [WyomingEvent] = []
    private let lock = NSLock()

    private init(connection: NWConnection) {
        self.connection = connection
    }

    /// Opens a connection.
    public static func connect(host: String, port: UInt16, timeout: TimeInterval = 5) async throws -> WyomingClient {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw WyomingClientError.connectionFailed("invalid port \(port)")
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let client = WyomingClient(connection: connection)
        try await withDeadline(timeout, onTimeout: { connection.cancel() }) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let once = ClientOnce()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.take() { c.resume() }
                    case .failed(let error), .waiting(let error):
                        if once.take() { c.resume(throwing: WyomingClientError.connectionFailed("\(error)")) }
                        connection.cancel()
                    case .cancelled:
                        if once.take() { c.resume(throwing: WyomingClientError.connectionFailed("cancelled")) }
                    default:
                        break
                    }
                }
                connection.start(queue: client.queue)
            }
        }
        return client
    }

    public func close() {
        connection.cancel()
    }

    public func send(_ event: WyomingEvent) async throws {
        let bytes = try WyomingEncoder.encode(event)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error {
                    c.resume(throwing: WyomingClientError.connectionFailed("\(error)"))
                } else {
                    c.resume()
                }
            })
        }
    }

    /// Next event from the server; an `error` event is thrown as `.server`.
    public func nextEvent(timeout: TimeInterval = 30) async throws -> WyomingEvent {
        let event = try await withDeadline(timeout, onTimeout: { [connection] in connection.cancel() }) {
            while true {
                if let event = self.popPending() { return event }
                let (data, complete) = try await self.receiveChunk()
                if let data, !data.isEmpty { try self.feed(data) }
                if complete, self.isPendingEmpty() { throw WyomingClientError.closed }
            }
        }
        if event.type == WyomingEventType.error {
            throw WyomingClientError.server(
                code: event.data["code"]?.stringValue ?? "error",
                message: event.data["text"]?.stringValue ?? "")
        }
        return event
    }

    // MARK: - High-level requests (one connection each, like Home Assistant)

    /// `describe` → `info`.
    public static func describe(host: String, port: UInt16) async throws -> WyomingEvent {
        let client = try await connect(host: host, port: port)
        defer { client.close() }
        try await client.send(WyomingEvent(type: WyomingEventType.describe))
        while true {
            let event = try await client.nextEvent(timeout: 10)
            if event.type == WyomingEventType.info { return event }
        }
    }

    /// `transcribe` + `audio-start` + `audio-chunk`… + `audio-stop` → `transcript`.
    public static func transcribe(
        host: String, port: UInt16, pcm: Data, format: AudioFormat, language: String?,
        framesPerChunk: Int = 1024, timeout: TimeInterval = 60
    ) async throws -> String {
        let client = try await connect(host: host, port: port)
        defer { client.close() }
        var transcribeData: [String: JSONValue] = [:]
        if let language { transcribeData["language"] = .string(language) }
        try await client.send(WyomingEvent(type: WyomingEventType.transcribe, data: transcribeData))
        try await client.send(.audioStart(format))
        let chunkBytes = max(1, framesPerChunk) * format.bytesPerFrame
        var offset = 0
        while offset < pcm.count {
            let end = min(pcm.count, offset + chunkBytes)
            try await client.send(.audioChunk(format, audio: pcm.subdata(in: offset..<end)))
            offset = end
        }
        try await client.send(.audioStop())
        while true {
            let event = try await client.nextEvent(timeout: timeout)
            if event.type == WyomingEventType.transcript {
                return event.data["text"]?.stringValue ?? ""
            }
        }
    }

    /// `synthesize` → `audio-start` + `audio-chunk`… + `audio-stop`. Returns the PCM and its format.
    public static func synthesize(
        host: String, port: UInt16, text: String, voice: String? = nil, timeout: TimeInterval = 60
    ) async throws -> (format: AudioFormat, pcm: Data) {
        let client = try await connect(host: host, port: port)
        defer { client.close() }
        var data: [String: JSONValue] = ["text": .string(text)]
        if let voice { data["voice"] = ["name": .string(voice)] }
        try await client.send(WyomingEvent(type: WyomingEventType.synthesize, data: data))
        var format: AudioFormat?
        var pcm = Data()
        while true {
            let event = try await client.nextEvent(timeout: timeout)
            switch event.type {
            case WyomingEventType.audioStart:
                format = AudioFormat(data: event.data)
            case WyomingEventType.audioChunk:
                if format == nil { format = AudioFormat(data: event.data) }
                if let payload = event.payload { pcm.append(payload) }
            case WyomingEventType.audioStop:
                guard let format else { throw WyomingClientError.unexpected("audio-stop without audio format") }
                return (format, pcm)
            default:
                continue
            }
        }
    }

    // MARK: - Internals

    private func receiveChunk() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let error {
                    c.resume(throwing: WyomingClientError.connectionFailed("\(error)"))
                } else {
                    c.resume(returning: (data, complete))
                }
            }
        }
    }

    private func feed(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            pending.append(contentsOf: try decoder.append(data))
        } catch {
            throw WyomingClientError.unexpected("\(error)")
        }
    }

    private func popPending() -> WyomingEvent? {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    private func isPendingEmpty() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending.isEmpty
    }
}

private final class ClientOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Runs `body` with a deadline. `onTimeout` must unblock `body` (e.g. cancel the
/// connection), because Network callbacks do not react to task cancellation.
private func withDeadline<T: Sendable>(
    _ seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            onTimeout()
            throw WyomingClientError.timeout
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
#endif
