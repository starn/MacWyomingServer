import AVFoundation
import Foundation
import Network
import Testing
import WyomingKit
@testable import WyomingServer

struct EchoMuseStreamingTests {
    private static func wav(frames: Int = 22050, unknownLength: Bool = false) -> Data {
        var pcm = Data()
        for frame in 0..<frames {
            var sample = Int16(sin(Double(frame) * 2 * .pi * 440 / 44100) * 12000).littleEndian
            for _ in 0..<2 { withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) } }
        }
        var file = PCM.wav(pcm: pcm, format: AudioFormat(rate: 44100, width: 2, channels: 2))
        if unknownLength {
            file.replaceSubrange(4..<8, with: [255, 255, 255, 255])
            file.replaceSubrange(40..<44, with: [255, 255, 255, 255])
        }
        return file
    }

    @Test(arguments: [1, 7, 511, 16384])
    func decodesFragmentedWAVAndFlushesResampler(chunkSize: Int) throws {
        let decoder = try EchoMuseAudioStreamDecoder()
        let input = Self.wav()
        var output = Data()
        var producedBeforeEOF = false
        for offset in stride(from: 0, to: input.count, by: chunkSize) {
            try decoder.append(Data(input[offset..<min(offset + chunkSize, input.count)]))
            while let pcm = try decoder.nextPCM() {
                #expect(pcm.count <= 8192)
                output.append(pcm)
                if offset + chunkSize < input.count { producedBeforeEOF = true }
            }
        }
        try decoder.finish()
        while let pcm = try decoder.nextPCM() { output.append(pcm) }
        #expect(producedBeforeEOF)
        #expect(abs(output.count - 48000) < 256)
        #expect(PCM.peakInt16(output) > 0.1)
        #expect(try decoder.nextPCM() == nil)
    }

    @Test func decodesOpenEndedFFmpegWAVWithoutEOF() throws {
        let decoder = try EchoMuseAudioStreamDecoder()
        let input = Self.wav(unknownLength: true)
        var bytes = 0
        for offset in stride(from: 0, to: input.count, by: 4096) {
            try decoder.append(Data(input[offset..<min(offset + 4096, input.count)]))
            while let pcm = try decoder.nextPCM() { bytes += pcm.count }
        }
        #expect(bytes > 40000)
    }

    @Test func rejectsInvalidStreamAndExcessivePacketBuffer() throws {
        let decoder = try EchoMuseAudioStreamDecoder()
        #expect(throws: (any Error).self) {
            try decoder.append(Data("#EXTM3U\n#EXT-X-VERSION:3\nnot an audio stream".utf8))
            try decoder.finish()
        }
        let full = try EchoMuseAudioStreamDecoder()
        let input = Self.wav(frames: 441000)
        #expect(throws: (any Error).self) {
            // Deliberately omit PCM pulls: an unbounded consumer must not fill memory.
            for offset in stride(from: 0, to: input.count, by: 16384) {
                try full.append(Data(input[offset..<min(offset + 16384, input.count)]))
            }
        }
    }

    @Test @MainActor func beginsPlayingChunkedHTTPBeforeTheServerClosesAndCancelsIdleReads() async throws {
        let server = try StreamingHTTPFixture(body: Self.wav(unknownLength: true))
        try await server.start()
        defer { server.stop() }
        let reader = try EchoMuseMediaStreamReader(url: server.url)
        defer { reader.cancel() }
        let started = ContinuousClock.now
        let pcm = try await reader.next()
        #expect(pcm?.isEmpty == false)
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(server.sentBody) // Server deliberately never sends HTTP EOF.

        let http = try EchoMuseHTTPStream(url: server.url)
        let consumer = Task {
            while let _ = try await http.next() {}
        }
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        do { try await consumer.value; Issue.record("Cancelled HTTP reader did not throw") }
        catch { #expect(error is CancellationError) }
        http.cancel()
    }

    @Test @MainActor func streamsToTheDotAndStopsWhileTheHTTPSourceRemainsOpen() async throws {
        let source = try StreamingHTTPFixture(body: Self.wav(unknownLength: true))
        let sink = try StreamingSpeakerFixture()
        try await source.start()
        try await sink.start()
        defer { source.stop(); sink.stop() }
        let connection = NWConnection(host: "127.0.0.1", port: sink.port, using: .tcp)
        connection.start(queue: .main)
        let socket = EchoMuseSocket(connection: connection, address: "127.0.0.1", identifyPeer: { _ in nil })
        defer { socket.close() }
        let playback = EchoMusePlayback(socket: socket)
        let player = EchoMuseMediaPlayback(playback: playback, setVolume: { _ in }, changed: { _ in }, log: { _, _ in })
        var p = ESPHomeProtobuf()
        p.fixed32(1, ESPHomeMediaPlayer.key)
        p.number(6, 1)
        p.string(7, source.url.absoluteString)
        player.command(try ESPHomeMediaPlayer.Command(ESPHomeProtobuf(decoding: p.encoded)), canPlay: true)
        defer { player.stop() }
        for _ in 0..<200 {
            if sink.audioFrames > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sink.audioFrames > 0)
        #expect(player.status.state == .playing)
        #expect(playback.busy)
        let stopped = ContinuousClock.now
        player.stop()
        await player.waitUntilStopped()
        #expect(stopped.duration(to: .now) < .seconds(3))
        #expect(player.status.state == .idle)
        #expect(!playback.busy)
        for _ in 0..<50 {
            if sink.finished { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sink.finished) // Cancellation emits the firmware's playback-end opcode.
    }

    @Test @MainActor func appliesHTTPBackPressureAndRejectsHTTPFailures() async throws {
        let server = try StreamingHTTPFixture(body: Data(repeating: 1, count: 2 * 1024 * 1024))
        try await server.start()
        defer { server.stop() }
        let http = try EchoMuseHTTPStream(url: server.url)
        defer { http.cancel() }
        try await Task.sleep(for: .milliseconds(250))
        #expect(http.bufferedBytes >= EchoMuseHTTPStream.highWaterBytes)
        #expect(http.bufferedBytes <= 1024 * 1024)
        var consumed = 0
        while consumed < 512 * 1024, let data = try await http.next() { consumed += data.count }
        #expect(consumed >= 512 * 1024) // Resuming below the low-water mark makes progress.

        let failed = try StreamingHTTPFixture(body: Data("not audio".utf8), status: 404)
        try await failed.start()
        defer { failed.stop() }
        let rejected = try EchoMuseHTTPStream(url: failed.url)
        defer { rejected.cancel() }
        do { _ = try await rejected.next(); Issue.record("HTTP 404 was accepted") }
        catch { #expect(!(error is CancellationError)) }
    }
}

/// HTTP/1.1 chunked fixture that intentionally leaves the response open, like a radio.
@MainActor
private final class StreamingHTTPFixture {
    private let listener: NWListener
    private let body: Data
    private let status: Int
    private var connections: [NWConnection] = []
    private(set) var sentBody = false
    private var ready: CheckedContinuation<Void, Error>?
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/stream")! }

    init(body: Data, status: Int = 200) throws {
        listener = try NWListener(using: .tcp, on: .any)
        self.body = body
        self.status = status
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                self.connections.append(connection)
                connection.start(queue: .main)
                self.receiveRequest(connection, pending: Data())
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ready = continuation
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, let ready = self.ready else { return }
                    switch state {
                    case .ready: self.ready = nil; ready.resume()
                    case .failed(let error): self.ready = nil; ready.resume(throwing: error)
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    private func receiveRequest(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, error == nil, !done, let data else { connection.cancel(); return }
                let request = pending + data
                guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                    self.receiveRequest(connection, pending: request)
                    return
                }
                let header = "HTTP/1.1 \(self.status) Test\r\nContent-Type: audio/wav\r\nTransfer-Encoding: chunked\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
                // Bounded server writes to let URLSession demonstrate its suspension behavior.
                for offset in stride(from: 0, to: self.body.count, by: 8192) {
                    let chunk = self.body[offset..<min(offset + 8192, self.body.count)]
                    var data = Data("\(String(chunk.count, radix: 16))\r\n".utf8)
                    data.append(chunk)
                    data.append(Data("\r\n".utf8))
                    connection.send(content: data, completion: .contentProcessed { _ in })
                }
                self.sentBody = true
            }
        }
    }

    func stop() { listener.cancel(); for connection in connections { connection.cancel() } }
}

/// Reads the same binary WebSocket frames the real Dot receives, without producing sound.
@MainActor
private final class StreamingSpeakerFixture {
    private let listener: NWListener
    private var ready: CheckedContinuation<Void, Error>?
    private var connection: NWConnection?
    private var input = Data()
    private(set) var audioFrames = 0
    private(set) var finished = false
    var port: NWEndpoint.Port { listener.port! }

    init() throws { listener = try NWListener(using: .tcp, on: .any) }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                self.connection = connection
                connection.start(queue: .main)
                self.receive(connection)
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ready = continuation
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, let ready = self.ready else { return }
                    switch state {
                    case .ready: self.ready = nil; ready.resume()
                    case .failed(let error): self.ready = nil; ready.resume(throwing: error)
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                if let data { self.input.append(data); self.consume() }
                if !done && error == nil { self.receive(connection) }
            }
        }
    }

    private func consume() {
        while input.count >= 2 {
            let start = input.startIndex
            let masked = input[start + 1] & 128 != 0
            var length = Int(input[start + 1] & 127)
            var header = 2
            if length == 126 {
                guard input.count >= 4 else { return }
                length = Int(input[start + 2]) << 8 | Int(input[start + 3])
                header = 4
            }
            guard length < 65536, !masked, input.count >= header + length else { return }
            let payload = input[(start + header)..<(start + header + length)]
            if payload.first == 2 { audioFrames += 1 }
            if payload.first == 3 { finished = true }
            input.removeFirst(header + length)
        }
    }

    func stop() { listener.cancel(); connection?.cancel() }
}
