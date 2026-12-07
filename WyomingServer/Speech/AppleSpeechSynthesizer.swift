import AVFoundation
import Foundation
import WyomingKit

/// TTS engine: `AVSpeechSynthesizer.write(_:toBufferCallback:)`, then conversion to 16-bit
/// interleaved PCM at the voice's native sample rate (announced as-is in `audio-start`).
struct AppleTextToSpeechEngine: TextToSpeechEngine {
    let state: VoiceServiceState

    func synthesize(text: String, voice: String?, language: String?) -> AsyncThrowingStream<SynthesisOutput, Error> {
        synthesizeLocally(text: text, language: nil)
    }

    func synthesizeLocally(text: String, language: String?) -> AsyncThrowingStream<SynthesisOutput, Error> {
        let resolved = state.resolveVoice(requested: nil, localLanguage: language)
        return AsyncThrowingStream { continuation in
            guard let resolved else {
                continuation.finish(throwing: VoiceServiceError(
                    code: "voice-unavailable",
                    message: "No voice is available for the configured language. Install one in System Settings > Accessibility > Spoken Content."))
                return
            }
            let job = SynthesisJob(text: text, voice: resolved, continuation: continuation)
            continuation.onTermination = { _ in job.cancel() }
            DispatchQueue.main.async { job.start() }
        }
    }
}

/// A synthesis in progress. Retained by `onTermination` until the stream ends.
final class SynthesisJob: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let text: String
    private let voice: AVSpeechSynthesisVoice
    private let continuation: AsyncThrowingStream<SynthesisOutput, Error>.Continuation
    private let lock = NSLock()
    private var synthesizer: AVSpeechSynthesizer?
    private var converter: StreamingConverter?
    private var announced: AudioFormat?
    private var finished = false
    private var lastActivity = Date()
    private var watchdog: Timer?

    /// Maximum delay without a new buffer before giving up.
    private static let stallTimeout: TimeInterval = 20

    init(text: String, voice: AVSpeechSynthesisVoice, continuation: AsyncThrowingStream<SynthesisOutput, Error>.Continuation) {
        self.text = text
        self.voice = voice
        self.continuation = continuation
    }

    /// Call on the main thread.
    func start() {
        guard !isFinished else { return }
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        self.synthesizer = synthesizer
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        synthesizer.write(utterance) { [weak self] buffer in
            self?.handle(buffer)
        }
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.checkStall()
        }
    }

    func cancel() {
        guard markFinished() else { return }
        DispatchQueue.main.async { [self] in
            synthesizer?.stopSpeaking(at: .immediate)
            invalidate()
        }
    }

    // MARK: - Buffers

    private func handle(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else {
            fail(VoiceServiceError(code: "tts-failed", message: "Unexpected buffer type"))
            return
        }
        if pcm.frameLength == 0 {
            // Empty buffer = end of synthesis.
            complete()
            return
        }
        do {
            guard let output = try convert(pcm) else { return }
            continuation.yield(.audio(output))
        } catch {
            fail(error)
        }
    }

    private func convert(_ pcm: AVAudioPCMBuffer) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        lastActivity = Date()
        let rate = Int(pcm.format.sampleRate.rounded())
        let channels = Int(pcm.format.channelCount)
        if let announced, announced.rate != rate || announced.channels != channels {
            throw VoiceServiceError(code: "tts-failed", message: "The voice's audio format changed during synthesis.")
        }
        if converter == nil {
            guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: pcm.format.sampleRate, channels: pcm.format.channelCount, interleaved: true) else {
                throw VoiceServiceError(code: "tts-failed", message: "Cannot create output format")
            }
            converter = StreamingConverter(outputFormat: target)
        }
        if announced == nil {
            let format = AudioFormat(rate: rate, width: 2, channels: channels)
            announced = format
            continuation.yield(.format(format))
        }
        guard let converted = try converter?.convert(pcm) else { return nil }
        return PCM.data(fromInt16Interleaved: converted)
    }

    // MARK: - Fin

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        // Some systems signal the end through the delegate rather than an empty buffer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.complete() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        complete()
    }

    private func checkStall() {
        let stalled: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return !finished && Date().timeIntervalSince(lastActivity) > Self.stallTimeout
        }()
        if stalled {
            fail(VoiceServiceError(code: "tts-timeout", message: "Speech synthesis stopped responding."))
        }
    }

    private func complete() {
        guard markFinished() else { return }
        let hadAudio: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return announced != nil
        }()
        if hadAudio {
            continuation.finish()
        } else {
            continuation.finish(throwing: VoiceServiceError(code: "tts-empty", message: "The voice produced no audio."))
        }
        DispatchQueue.main.async { [self] in invalidate() }
    }

    private func fail(_ error: Error) {
        guard markFinished() else { return }
        continuation.finish(throwing: error)
        DispatchQueue.main.async { [self] in
            synthesizer?.stopSpeaking(at: .immediate)
            invalidate()
        }
    }

    private var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    private func markFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }

    private func invalidate() {
        watchdog?.invalidate()
        watchdog = nil
        synthesizer?.delegate = nil
        synthesizer = nil
    }
}
