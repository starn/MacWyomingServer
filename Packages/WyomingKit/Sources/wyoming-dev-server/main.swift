// Serveur Wyoming de développement (POSIX) : même machine à états que l'app,
// avec des moteurs déterministes. Permet de valider le protocole contre la
// bibliothèque Python « wyoming » sur n'importe quel système (Linux, macOS).
//
//   swift run wyoming-dev-server 10399
//
// STT : renvoie « octets=<n> rate=<r> » ; TTS : sinusoïde 440 Hz, 16 kHz mono, 16 bits,
// 50 ms par caractère.

import Foundation
import WyomingKit

#if canImport(Glibc)
import Glibc
private let sockStream = Int32(SOCK_STREAM.rawValue)
#elseif canImport(Darwin)
import Darwin
private let sockStream = SOCK_STREAM
#endif

final class CountingSession: SpeechToTextSession, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    private let format: AudioFormat
    init(format: AudioFormat) { self.format = format }
    func appendAudio(_ pcm: Data) async throws {
        lock.withLock { bytes += pcm.count }
    }
    func finish() async throws -> String {
        let count = lock.withLock { bytes }
        return "bytes=\(count) rate=\(format.rate)"
    }
    func cancel() async {}
}

struct CountingSTT: SpeechToTextEngine {
    func beginTranscription(language: String, format: AudioFormat) async throws -> any SpeechToTextSession {
        CountingSession(format: format)
    }
}

struct ToneTTS: TextToSpeechEngine {
    func synthesize(text: String, voice: String?, language: String?) -> AsyncThrowingStream<SynthesisOutput, Error> {
        AsyncThrowingStream { continuation in
            let format = AudioFormat(rate: 16_000, width: 2, channels: 1)
            continuation.yield(.format(format))
            let samples = text.count * 800
            var pcm = Data(capacity: samples * 2)
            for i in 0..<samples {
                let v = Int16(8_000 * sin(2 * Double.pi * 440 * Double(i) / 16_000))
                withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
            }
            // Blocs de taille irrégulière pour exercer le redécoupage.
            var offset = 0
            var size = 777
            while offset < pcm.count {
                let end = min(pcm.count, offset + size)
                continuation.yield(.audio(pcm.subdata(in: offset..<end)))
                offset = end
                size = size == 777 ? 3001 : 777
            }
            continuation.finish()
        }
    }
}

final class SocketWriter: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    init(fd: Int32) { self.fd = fd }
    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { throw CancellationError() }
                offset += n
            }
        }
    }
}

let port = UInt16(CommandLine.arguments.dropFirst().first ?? "10399") ?? 10399
let description = ServiceDescription(
    appName: "Wyoming Server (dev)", appVersion: "dev", language: "fr-FR", sttInstalled: true,
    voices: [
        VoiceDescription(id: "dev.tone.440", displayName: "Tone 440 Hz", language: "fr-FR"),
        VoiceDescription(id: "dev.tone.alt", displayName: "Tone (alt)", language: "fr-FR"),
    ])
let provider = StaticDescriptionProvider(description)

let listenFD = socket(AF_INET, sockStream, 0)
var yes: Int32 = 1
setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
var addr = sockaddr_in()
addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = port.bigEndian
addr.sin_addr.s_addr = inet_addr("127.0.0.1")
let bound = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
}
guard bound == 0, listen(listenFD, 16) == 0 else {
    FileHandle.standardError.write("Cannot listen on 127.0.0.1:\(port) (errno \(errno))\n".data(using: .utf8)!)
    exit(1)
}
FileHandle.standardOutput.write("wyoming-dev-server ready on 127.0.0.1:\(port)\n".data(using: .utf8)!)

while true {
    let clientFD = accept(listenFD, nil, nil)
    if clientFD < 0 { continue }
    let writer = SocketWriter(fd: clientFD)
    let handler = WyomingSessionHandler(
        stt: CountingSTT(), tts: ToneTTS(), describer: provider,
        send: { data in try writer.write(data) })
    let (stream, continuation) = AsyncStream.makeStream(of: InboundItem.self)
    Task.detached {
        for await item in stream {
            if await handler.handle(item) == false { break }
        }
        await handler.close()
        close(clientFD)
    }
    Thread.detachNewThread {
        var decoder = WyomingDecoder()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = recv(clientFD, &buffer, buffer.count, 0)
            if n <= 0 { break }
            do {
                for event in try decoder.append(Data(buffer[0..<n])) {
                    continuation.yield(.event(event))
                }
            } catch let error as WyomingProtocolError {
                continuation.yield(.protocolError(error))
                break
            } catch {
                break
            }
        }
        continuation.finish()
    }
}
