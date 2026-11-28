import CryptoKit
import Foundation
import Network

/// TLS is provided by Network.framework. Read the HTTP upgrade on this connection
/// so the path and authentication header stay attached to the same peer.
@MainActor
final class EchoMuseSocket {
    enum Path { case control, data, modelTransfer }
    enum Opcode: UInt8 { case continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10 }

    let connection: NWConnection
    let address: NWEndpoint.Host
    private(set) var path: Path?
    private(set) var deviceID: String?
    private var registrationToken: String?
    private(set) var closed = false
    private var closing = false
    var onMessage: ((EchoMuseSocket, Opcode, Data) -> Void)?
    var onClose: ((EchoMuseSocket) -> Void)?
    var onAuthenticationRejected: (() -> Void)?
    var authorizeModelTransfer: ((String) -> Bool)?
    var onModelTransferReady: ((EchoMuseSocket) -> Void)?
    var onPong: ((Data) -> Void)?
    private let identifyPeer: (String?) -> String?
    private var input = Data()
    private var fragment: (Opcode, Data)?
    private var watchdog: Task<Void, Never>?
    private var receivedAt = ContinuousClock.now
    private let maxMessage = 64 * 1024

    init(connection: NWConnection, address: NWEndpoint.Host, identifyPeer: @escaping (String?) -> String?) {
        self.connection = connection
        self.address = address
        self.identifyPeer = identifyPeer
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.closed else { return }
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
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                let age = self.receivedAt.duration(to: .now)
                if self.path == nil || self.deviceID == nil || age >= .seconds(30) {
                    self.close()
                    return
                }
                self.send(.ping, Data())
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        watchdog?.cancel()
        connection.cancel()
        onClose?(self)
    }

    func sendJSON(_ object: [String: Any], closeAfter: Bool = false) {
        guard !closed, !closing, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        if closeAfter { closing = true }
        send(.text, data, closeAfter: closeAfter)
    }

    func takeRegistrationToken() -> String? {
        defer { registrationToken = nil }
        return registrationToken
    }

    func approveRegistration(for id: String) { deviceID = id }

    func endPlayback() {
        if !closed { send(.binary, Data([0x03])) }
    }

    func sendBinary(_ data: Data) async throws {
        guard !closed else { throw CancellationError() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Self.frame(.binary, data), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func ping(_ payload: Data) {
        if !closed { send(.ping, payload) }
    }

    private func send(_ opcode: Opcode, _ data: Data, closeAfter: Bool = false) {
        connection.send(content: Self.frame(opcode, data), completion: .contentProcessed { [weak self] error in
            if closeAfter || error != nil { Task { @MainActor in self?.close() } }
        })
    }

    static func frame(_ opcode: Opcode, _ data: Data) -> Data {
        var frame = Data([0x80 | opcode.rawValue])
        if data.count < 126 {
            frame.append(UInt8(data.count))
        } else {
            precondition(data.count <= Int(UInt16.max))
            frame.append(contentsOf: [126, UInt8(data.count >> 8), UInt8(truncatingIfNeeded: data.count)])
        }
        frame.append(data)
        return frame
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                do {
                    if let data, !data.isEmpty {
                        self.input.append(data)
                        try self.consume()
                    }
                } catch {
                    self.close()
                }
                if complete || error != nil { self.close() }
                if !self.closed, !self.closing { self.receive() }
            }
        }
    }

    private func consume() throws {
        if path == nil {
            let separator = Data([13, 10, 13, 10])
            guard let end = input.range(of: separator) else {
                if input.count > 8192 { throw EchoMuseFailure("Oversized WebSocket upgrade.") }
                return
            }
            guard end.upperBound - input.startIndex <= 8192,
                  let request = String(data: input.prefix(upTo: end.lowerBound), encoding: .utf8) else {
                throw EchoMuseFailure("Invalid WebSocket upgrade.")
            }
            input.removeSubrange(..<end.upperBound)
            try upgrade(request)
        }
        while !closed, !closing, try consumeFrame() {}
    }

    private func upgrade(_ request: String) throws {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1" else {
            throw EchoMuseFailure("Invalid WebSocket request.")
        }
        let requestPath = parts[1]
        let path: Path
        switch requestPath {
        case "/control": path = .control
        case "/data": path = .data
        default:
            guard requestPath.hasPrefix("/shell/") else { throw EchoMuseFailure("Unknown WebSocket path.") }
            path = .modelTransfer
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw EchoMuseFailure("Invalid HTTP header.") }
            let name = line[..<colon].lowercased()
            guard headers[name] == nil else { throw EchoMuseFailure("Duplicate HTTP header.") }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let connectionOptions = headers["connection"]?.lowercased().split(separator: ",") ?? []
        guard headers["upgrade"]?.lowercased() == "websocket", headers["sec-websocket-version"] == "13",
              connectionOptions.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }),
              let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16 else {
            throw EchoMuseFailure("Invalid WebSocket upgrade.")
        }
        let id = identifyPeer(headers["x-em-token"])
        if path == .modelTransfer {
            guard let id, requestPath == "/shell/\(id)", authorizeModelTransfer?(id) == true else {
                throw EchoMuseFailure("No model transfer is pending for this Echo Dot.")
            }
        }
        // Unknown devices may send a registration on the control socket only.
        guard id != nil || path == .control else {
            onAuthenticationRejected?()
            throw EchoMuseFailure("WebSocket authentication failed.")
        }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let accept = Data(digest).base64EncodedString()
        let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { Task { @MainActor in self?.close() } }
        })
        self.path = path
        if id == nil, path == .control { registrationToken = headers["x-em-token"] }
        deviceID = id
        receivedAt = .now
        if path == .modelTransfer { onModelTransferReady?(self) }
    }

    static func tokensMatch(_ expected: String, _ actual: String) -> Bool {
        guard expected.utf8.count == actual.utf8.count else { return false }
        return zip(expected.utf8, actual.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func consumeFrame() throws -> Bool {
        guard input.count >= 2 else { return false }
        let start = input.startIndex
        let first = input[start]
        let second = input[start + 1]
        guard first & 0x70 == 0, second & 0x80 != 0, let opcode = Opcode(rawValue: first & 0x0f) else {
            throw EchoMuseFailure("Invalid WebSocket frame.")
        }
        let final = first & 0x80 != 0
        let control = opcode.rawValue >= 8
        let lengthCode = Int(second & 0x7f)
        guard !control || (final && lengthCode <= 125) else { throw EchoMuseFailure("Invalid control frame.") }
        let lengthBytes = lengthCode == 126 ? 2 : lengthCode == 127 ? 8 : 0
        let maskStart = start + 2 + lengthBytes
        let payloadStart = maskStart + 4
        guard input.endIndex >= payloadStart else { return false }
        var length = lengthBytes == 0 ? lengthCode : 0
        for byte in input[(start + 2)..<maskStart] {
            length = (length << 8) | Int(byte)
            if length > maxMessage { throw EchoMuseFailure("Oversized WebSocket frame.") }
        }
        guard input.endIndex - payloadStart >= length else { return false }
        let mask = Array(input[maskStart..<payloadStart])
        let payload = Data(input[payloadStart..<(payloadStart + length)].enumerated().map { $0.element ^ mask[$0.offset % 4] })
        input.removeSubrange(..<(payloadStart + length))
        receivedAt = .now
        switch opcode {
        case .ping: send(.pong, payload)
        case .pong: onPong?(payload)
        case .close:
            connection.send(content: Self.frame(.close, payload), completion: .contentProcessed { [weak self] _ in
                Task { @MainActor in self?.close() }
            })
            return false
        case .continuation:
            guard let (kind, previous) = fragment, previous.count + length <= maxMessage else {
                throw EchoMuseFailure("Invalid WebSocket continuation.")
            }
            var bytes = previous
            bytes.append(payload)
            fragment = final ? nil : (kind, bytes)
            if final { onMessage?(self, kind, bytes) }
        case .text, .binary:
            guard fragment == nil else { throw EchoMuseFailure("Interrupted WebSocket message.") }
            if final { onMessage?(self, opcode, payload) }
            else { fragment = (opcode, payload) }
        }
        return true
    }
}
