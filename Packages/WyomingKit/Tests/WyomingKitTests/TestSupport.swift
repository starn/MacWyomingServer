import Foundation
@testable import WyomingKit

/// Collecte les octets envoyés par une session et les redécode en événements.
final class SentEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder = WyomingDecoder()
    private var events: [WyomingEvent] = []
    var failWrites = false

    func receive(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if failWrites { throw CancellationError() }
        events.append(contentsOf: try decoder.append(data))
    }

    var all: [WyomingEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    var types: [String] { all.map(\.type) }
}

/// STT factice : enregistre l'audio reçu et renvoie un texte fixe.
final class MockSTTSession: SpeechToTextSession, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var received = Data()
    private(set) var cancelled = false
    private(set) var finished = false
    let text: String
    let failOnFinish: Bool

    init(text: String, failOnFinish: Bool) {
        self.text = text
        self.failOnFinish = failOnFinish
    }

    func appendAudio(_ pcm: Data) async throws {
        lock.withLock { received.append(pcm) }
    }

    func finish() async throws -> String {
        lock.withLock { finished = true }
        if failOnFinish { throw VoiceServiceError(code: "stt-failed", message: "échec simulé") }
        return text
    }

    func cancel() async {
        lock.withLock { cancelled = true }
    }

    var receivedBytes: Data {
        lock.lock(); defer { lock.unlock() }
        return received
    }

    var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

final class MockSTT: SpeechToTextEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [MockSTTSession] = []
    private(set) var formats: [AudioFormat] = []
    var text = "allume la lumière du salon"
    var failOnFinish = false
    var beginError: VoiceServiceError?

    func beginTranscription(language: String, format: AudioFormat) async throws -> any SpeechToTextSession {
        if let beginError { throw beginError }
        let session = MockSTTSession(text: text, failOnFinish: failOnFinish)
        lock.withLock {
            sessions.append(session)
            formats.append(format)
        }
        return session
    }

    var lastSession: MockSTTSession? {
        lock.lock(); defer { lock.unlock() }
        return sessions.last
    }
}

/// TTS factice : 22,05 kHz mono 16 bits, `frames` trames d'échantillons croissants.
struct MockTTS: TextToSpeechEngine {
    var frames = 2_500
    var rate = 22_050
    var failAfterFormat = false
    var produceNothing = false

    func synthesize(text: String, voice: String?, language: String?) -> AsyncThrowingStream<SynthesisOutput, Error> {
        AsyncThrowingStream { continuation in
            if produceNothing {
                continuation.finish()
                return
            }
            continuation.yield(.format(AudioFormat(rate: rate, width: 2, channels: 1)))
            if failAfterFormat {
                continuation.finish(throwing: VoiceServiceError(code: "tts-failed", message: "voix indisponible"))
                return
            }
            var pcm = Data()
            for i in 0..<frames {
                let v = Int16(truncatingIfNeeded: i)
                withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
            }
            // Découpage volontairement irrégulier (et une fois au milieu d'un échantillon).
            continuation.yield(.audio(pcm.prefix(1001)))
            continuation.yield(.audio(pcm.dropFirst(1001)))
            continuation.finish()
        }
    }
}

func makeDescription(sttInstalled: Bool = true) -> ServiceDescription {
    ServiceDescription(
        appName: "Voix Locale", appVersion: "1.0", language: "fr-FR", sttInstalled: sttInstalled,
        voices: [VoiceDescription(id: "com.apple.voice.compact.fr-FR.Thomas", displayName: "Thomas", language: "fr-FR")])
}

func encode(_ events: [WyomingEvent]) -> Data {
    var out = Data()
    for e in events { out.append(try! WyomingEncoder.encode(e)) }
    return out
}

func pcm16(frames: Int, channels: Int = 1) -> Data {
    Data(repeating: 0x11, count: frames * 2 * channels)
}

final class LoggedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [WyomingLogEvent] = []
    func append(_ event: WyomingLogEvent) { lock.withLock { events.append(event) } }
    var all: [WyomingLogEvent] { lock.withLock { events } }
}
