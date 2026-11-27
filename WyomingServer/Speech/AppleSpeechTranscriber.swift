import AVFoundation
import Foundation
import Speech
import WyomingKit

/// On-device transcription session (SpeechAnalyzer + SpeechTranscriber).
/// Used both by the Wyoming server and by the audio-file test.
final class AppleTranscriptionSession: @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let inputBuilder: AsyncStream<AnalyzerInput>.Continuation
    private let resultsTask: Task<String, Error>
    private let converter: StreamingConverter
    private let lock = NSLock()
    private var ended = false

    private init(
        analyzer: SpeechAnalyzer,
        inputBuilder: AsyncStream<AnalyzerInput>.Continuation,
        resultsTask: Task<String, Error>,
        analyzerFormat: AVAudioFormat
    ) {
        self.analyzer = analyzer
        self.inputBuilder = inputBuilder
        self.resultsTask = resultsTask
        self.converter = StreamingConverter(outputFormat: analyzerFormat)
    }

    /// Prepares an analysis for the given BCP 47 language. Fails cleanly when
    /// SpeechTranscriber is unavailable or the model is not installed.
    static func start(language: String) async throws -> AppleTranscriptionSession {
        guard await SpeechTranscriber.isAvailable else {
            throw VoiceServiceError(
                code: "stt-unavailable",
                message: "SpeechTranscriber is not available on this Mac.")
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
            throw VoiceServiceError(
                code: "unsupported-language",
                message: "Language \(language) is not supported by SpeechTranscriber.")
        }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            throw VoiceServiceError(
                code: "model-not-installed",
                message: "The speech model for \(locale.identifier(.bcp47)) is not installed. Open the app's Settings and click \"Install Model\".")
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw VoiceServiceError(code: "stt-unavailable", message: "No audio format is compatible with the installed model.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (inputSequence, inputBuilder) = AsyncStream.makeStream(of: AnalyzerInput.self)

        // The `.transcription` preset only publishes finalized results.
        let resultsTask = Task<String, Error> {
            var segments: [String] = []
            for try await result in transcriber.results {
                let segment = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !segment.isEmpty { segments.append(segment) }
            }
            return segments.joined(separator: " ")
        }

        do {
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            inputBuilder.finish()
            resultsTask.cancel()
            throw VoiceServiceError(code: "stt-failed", message: "Could not start SpeechAnalyzer: \(error.localizedDescription)")
        }
        return AppleTranscriptionSession(
            analyzer: analyzer, inputBuilder: inputBuilder, resultsTask: resultsTask, analyzerFormat: analyzerFormat)
    }

    /// Appends audio in any PCM format supported by AVAudioConverter.
    func append(_ buffer: AVAudioPCMBuffer) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        if let converted = try converter.convert(buffer) {
            inputBuilder.yield(AnalyzerInput(buffer: converted))
        }
    }

    /// Ends the input sequence (once), optionally draining the resampler.
    private func endInput(flush: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        ended = true
        if flush, let tail = try? converter.flush() {
            inputBuilder.yield(AnalyzerInput(buffer: tail))
        }
        inputBuilder.finish()
    }

    /// Ends input and waits for the final text.
    func finish() async throws -> String {
        endInput(flush: true)
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return try await resultsTask.value
        } catch {
            throw VoiceServiceError(code: "stt-failed", message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    /// Abandons the analysis (client disconnected, server stopped).
    func cancel() async {
        endInput(flush: false)
        resultsTask.cancel()
        try? await analyzer.cancelAndFinishNow()
    }
}

/// Wyoming → SpeechAnalyzer adapter: converts network PCM into AVFoundation buffers.
final class WyomingTranscriptionSession: SpeechToTextSession, @unchecked Sendable {
    private let inner: AppleTranscriptionSession
    private let format: AudioFormat

    init(inner: AppleTranscriptionSession, format: AudioFormat) {
        self.inner = inner
        self.format = format
    }

    func appendAudio(_ pcm: Data) async throws {
        guard let buffer = PCM.makeBuffer(pcm: pcm, format: format) else { return }
        try inner.append(buffer)
    }

    func finish() async throws -> String {
        try await inner.finish()
    }

    func cancel() async {
        await inner.cancel()
    }
}

/// STT engine exposed to the Wyoming server.
struct AppleSpeechToTextEngine: SpeechToTextEngine {
    func beginTranscription(language: String, format: AudioFormat) async throws -> any SpeechToTextSession {
        guard PCM.avFormat(for: format) != nil else {
            throw VoiceServiceError(code: "unsupported-audio-format", message: "Unsupported audio format: \(format)")
        }
        let session = try await AppleTranscriptionSession.start(language: language)
        return WyomingTranscriptionSession(inner: session, format: format)
    }
}
