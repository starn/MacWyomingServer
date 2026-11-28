#if canImport(Network)
import Darwin
import Foundation
import Network
import XCTest
@testable import WyomingKit

/// Tests de bout en bout sur la boucle locale avec `NWListener` (macOS uniquement).
final class ServerTests: XCTestCase {
    private func makeServer(port: UInt16 = 0, idleTimeout: TimeInterval = 60) -> WyomingServer {
        WyomingServer(
            configuration: .init(port: port, idleTimeout: idleTimeout),
            stt: MockSTT(), tts: MockTTS(), describer: StaticDescriptionProvider(makeDescription()))
    }

    func testDescribeOverTCPWithFragmentedWrites() async throws {
        let server = makeServer()
        let port = try await server.start()
        let client = try await TestClient.connect(port: port)
        // Envoi octet par octet d'un describe.
        for byte in try WyomingEncoder.encode(WyomingEvent(type: "describe")) {
            try await client.send(Data([byte]))
        }
        let info = try await client.nextEvent()
        XCTAssertEqual(info.type, "info")
        client.close()
        await server.stop()
    }

    func testSTTAndTTSOverTCPWithCoalescedWrites() async throws {
        let server = makeServer()
        let port = try await server.start()
        let client = try await TestClient.connect(port: port)
        let f = AudioFormat(rate: 16000, width: 2, channels: 1)
        // Tous les événements STT regroupés dans une seule écriture.
        try await client.send(encode([
            WyomingEvent(type: "transcribe", data: ["language": "fr"]),
            .audioStart(f), .audioChunk(f, audio: pcm16(frames: 1600)), .audioStop(),
            WyomingEvent(type: "synthesize", data: ["text": "Il est midi"]),
        ]))
        let transcript = try await client.nextEvent()
        XCTAssertEqual(transcript.type, "transcript")
        var types: [String] = []
        while types.last != "audio-stop" { types.append(try await client.nextEvent().type) }
        XCTAssertEqual(types.first, "audio-start")
        client.close()
        await server.stop()
    }

    func testParallelClients() async throws {
        let server = makeServer()
        let port = try await server.start()
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let client = try await TestClient.connect(port: port)
                    defer { client.close() }
                    try await client.send(encode([WyomingEvent(type: "describe")]))
                    return try await client.nextEvent().type
                }
            }
            var count = 0
            for try await type in group {
                XCTAssertEqual(type, "info")
                count += 1
            }
            XCTAssertEqual(count, 6)
        }
        await server.stop()
    }

    func testInvalidLengthClosesConnectionWithError() async throws {
        let server = makeServer()
        let port = try await server.start()
        let client = try await TestClient.connect(port: port)
        try await client.send(Data("{\"type\":\"audio-chunk\",\"payload_length\":-5}\n".utf8))
        let error = try await client.nextEvent()
        XCTAssertEqual(error.type, "error")
        XCTAssertEqual(error.data["code"], "protocol-error")
        let closed = try await client.waitForClose()
        XCTAssertTrue(closed)
        await server.stop()
    }

    func testStopClosesListenerAndOpenSessions() async throws {
        let server = makeServer()
        let port = try await server.start()
        let client = try await TestClient.connect(port: port)
        let f = AudioFormat(rate: 16000, width: 2, channels: 1)
        try await client.send(encode([WyomingEvent(type: "transcribe"), .audioStart(f)]))
        try await waitUntil { server.activeConnectionCount == 1 }
        await server.stop()
        let closed = try await client.waitForClose()
        XCTAssertTrue(closed, "La session ouverte doit être fermée par stop()")
        XCTAssertEqual(server.activeConnectionCount, 0)
        // L'écoute est fermée : une nouvelle connexion échoue.
        do {
            let late = try await TestClient.connect(port: port, timeout: 2)
            try await late.send(encode([WyomingEvent(type: "describe")]))
            _ = try await late.nextEvent(timeout: 2)
            XCTFail("Connexion acceptée après stop()")
        } catch {}
    }

    func testRestartOnSamePortAfterStop() async throws {
        let first = makeServer()
        let port = try await first.start()
        let client = try await TestClient.connect(port: port)
        try await client.send(encode([WyomingEvent(type: "describe")]))
        _ = try await client.nextEvent()
        await first.stop()
        client.close()
        let second = makeServer(port: port)
        let reopened = try await second.start()
        XCTAssertEqual(reopened, port)
        await second.stop()
    }

    func testPortInUseIsReported() async throws {
        // Occupant « étranger » : socket BSD classique sans SO_REUSEPORT.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 1), 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let busyPort = UInt16(bigEndian: addr.sin_port)

        let server = makeServer(port: busyPort)
        do {
            try await server.start()
            XCTFail("Le démarrage aurait dû échouer")
            await server.stop()
        } catch let error as WyomingServer.ServerError {
            XCTAssertEqual(error, .portInUse(busyPort))
            XCTAssertNotNil(error.errorDescription)
        }
    }

    func testIdleConnectionIsClosed() async throws {
        let server = makeServer(idleTimeout: 1)
        let port = try await server.start()
        let client = try await TestClient.connect(port: port)
        let closed = try await client.waitForClose(timeout: 6)
        XCTAssertTrue(closed)
        await server.stop()
    }

    // MARK: WyomingClient (end-to-end, like the app's Test window)

    func testClientDescribeTranscribeSynthesize() async throws {
        let stt = MockSTT()
        let server = WyomingServer(
            configuration: .init(port: 0), stt: stt, tts: MockTTS(frames: 2_500),
            describer: StaticDescriptionProvider(makeDescription()))
        let port = try await server.start()

        let info = try await WyomingClient.describe(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.type, "info")

        let format = AudioFormat(rate: 16_000, width: 2, channels: 1)
        let text = try await WyomingClient.transcribe(
            host: "127.0.0.1", port: port, pcm: pcm16(frames: 16_000), format: format, language: "fr")
        XCTAssertEqual(text, "allume la lumière du salon")
        XCTAssertEqual(stt.lastSession?.receivedBytes.count, 32_000)

        let (ttsFormat, audio) = try await WyomingClient.synthesize(host: "127.0.0.1", port: port, text: text)
        XCTAssertEqual(ttsFormat, AudioFormat(rate: 22_050, width: 2, channels: 1))
        XCTAssertEqual(audio.count, 5_000)
        await server.stop()
    }

    func testClientSurfacesServerError() async throws {
        let server = makeServer()
        let port = try await server.start()
        do {
            _ = try await WyomingClient.transcribe(
                host: "127.0.0.1", port: port, pcm: pcm16(frames: 10),
                format: AudioFormat(rate: 16_000, width: 2, channels: 1), language: "de")
            XCTFail("Expected an unsupported-language error")
        } catch let error as WyomingClientError {
            guard case .server(let code, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(code, "unsupported-language")
        }
        await server.stop()
    }

    func testClientReportsConnectionFailureWhenServerStopped() async throws {
        let server = makeServer()
        let port = try await server.start()
        await server.stop()
        do {
            _ = try await WyomingClient.describe(host: "127.0.0.1", port: port)
            XCTFail("Expected a connection failure")
        } catch let error as WyomingClientError {
            switch error {
            case .connectionFailed, .closed, .timeout: break
            default: XCTFail("\(error)")
            }
        }
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping @Sendable () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw TestClient.Failure.timeout }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

/// Client TCP minimal pour les tests.
final class TestClient: @unchecked Sendable {
    enum Failure: Error { case timeout, closed, connectFailed(String) }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "test.client")
    private var decoder = WyomingDecoder()
    private var pending: [WyomingEvent] = []

    private init(connection: NWConnection) {
        self.connection = connection
    }

    static func connect(port: UInt16, timeout: TimeInterval = 5) async throws -> TestClient {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let client = TestClient(connection: connection)
        try await withTimeout(timeout, onTimeout: { connection.cancel() }) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let once = OnceFlag()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: if once.take() { c.resume() }
                    case .failed(let e), .waiting(let e):
                        if once.take() { c.resume(throwing: Failure.connectFailed("\(e)")) }
                        connection.cancel()
                    case .cancelled: if once.take() { c.resume(throwing: Failure.closed) }
                    default: break
                    }
                }
                connection.start(queue: client.queue)
            }
        }
        return client
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }

    func nextEvent(timeout: TimeInterval = 5) async throws -> WyomingEvent {
        try await withTimeout(timeout, onTimeout: { self.close() }) {
            while true {
                if let event = self.popPending() { return event }
                let (data, complete) = try await self.receiveChunk()
                if let data { self.feed(data) }
                if complete, self.isPendingEmpty() { throw Failure.closed }
            }
        }
    }

    /// Attend la fermeture côté serveur (EOF ou erreur).
    func waitForClose(timeout: TimeInterval = 5) async throws -> Bool {
        let timedOut = OnceFlag()
        return try await withTimeout(timeout, onTimeout: { _ = timedOut.take(); self.close() }) {
            while true {
                do {
                    let (_, complete) = try await self.receiveChunk()
                    if complete { return true }
                } catch {
                    // Une erreur provoquée par notre propre délai n'est pas une fermeture serveur.
                    return !timedOut.isSet
                }
            }
        }
    }

    func close() { connection.cancel() }

    private func receiveChunk() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let error { c.resume(throwing: error) } else { c.resume(returning: (data, complete)) }
            }
        }
    }

    private func feed(_ data: Data) {
        queue.sync {
            if let events = try? decoder.append(data) { pending.append(contentsOf: events) }
        }
    }

    private func popPending() -> WyomingEvent? {
        queue.sync { pending.isEmpty ? nil : pending.removeFirst() }
    }

    private func isPendingEmpty() -> Bool { queue.sync { pending.isEmpty } }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return done
    }

    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Exécute `body` avec un délai. `onTimeout` doit débloquer `body` (ex. annuler la
/// connexion) car les rappels Network ne réagissent pas à l'annulation de tâche.
func withTimeout<T: Sendable>(
    _ seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void = {},
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            onTimeout()
            throw TestClient.Failure.timeout
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}
#endif
