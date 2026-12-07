import Foundation

/// Robustness limits for one session.
public struct SessionLimits: Sendable, Equatable {
    /// Maximum STT audio duration accepted per request.
    public var maxTranscriptionSeconds: Int
    /// Maximum text length to synthesize (characters).
    public var maxSynthesisCharacters: Int
    /// PCM frames per `audio-chunk` sent for TTS.
    public var ttsFramesPerChunk: Int

    public init(maxTranscriptionSeconds: Int = 120, maxSynthesisCharacters: Int = 10_000, ttsFramesPerChunk: Int = 1024) {
        self.maxTranscriptionSeconds = maxTranscriptionSeconds
        self.maxSynthesisCharacters = maxSynthesisCharacters
        self.ttsFramesPerChunk = ttsFramesPerChunk
    }
}

/// Level meter for 16-bit little-endian PCM: peak and RMS, in dBFS.
public struct AudioMeter: Sendable, Equatable {
    /// Level reported for digital silence (no non-zero sample).
    public static let silenceFloorDBFS = -120.0

    public private(set) var sampleCount = 0
    private var peak = 0
    private var sumOfSquares = 0.0

    public init() {}

    /// Adds 16-bit little-endian samples; a trailing odd byte is ignored.
    public mutating func append(_ pcm: Data) {
        pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var i = 0
            while i + 1 < raw.count {
                let sample = Int(Int16(bitPattern: UInt16(raw[i]) | UInt16(raw[i + 1]) << 8))
                peak = max(peak, abs(sample))
                sumOfSquares += Double(sample * sample)
                i += 2
            }
            sampleCount += raw.count / 2
        }
    }

    public var peakDBFS: Double { Self.dbfs(Double(peak)) }

    public var rmsDBFS: Double {
        guard sampleCount > 0 else { return Self.silenceFloorDBFS }
        return Self.dbfs((sumOfSquares / Double(sampleCount)).squareRoot())
    }

    private static func dbfs(_ amplitude: Double) -> Double {
        guard amplitude > 0 else { return silenceFloorDBFS }
        return max(20 * log10(amplitude / 32768), silenceFloorDBFS)
    }
}

/// Item received from a connection: a decoded event or a protocol error.
public enum InboundItem: Sendable {
    case event(WyomingEvent)
    case protocolError(WyomingProtocolError)
}

/// State machine for one Wyoming connection, independent of the transport.
///
/// Items must be passed in arrival order, awaiting each `handle(_:)` before the next
/// (one consumer task per connection). Each connection has its own instance, so
/// concurrent requests are processed in parallel.
public actor WyomingSessionHandler {
    public typealias Sender = @Sendable (Data) async throws -> Void

    private enum STTState {
        case idle
        /// `transcribe` received, waiting for `audio-start`.
        case pending(language: String?)
        case streaming(session: any SpeechToTextSession, format: AudioFormat, language: String, receivedBytes: Int, remainder: Data)
        /// Request refused (language, format, model): audio is ignored until `audio-stop`.
        case rejected
    }

    private let stt: any SpeechToTextEngine
    private let tts: any TextToSpeechEngine
    private let describer: any ServiceDescriptionProvider
    private let limits: SessionLimits
    private let send: Sender
    private let logger: WyomingLogger?
    private var sttState: STTState = .idle
    private var audioMeter = AudioMeter()
    private var isClosed = false

    public init(
        stt: any SpeechToTextEngine,
        tts: any TextToSpeechEngine,
        describer: any ServiceDescriptionProvider,
        limits: SessionLimits = SessionLimits(),
        logger: WyomingLogger? = nil,
        send: @escaping Sender
    ) {
        self.stt = stt
        self.tts = tts
        self.describer = describer
        self.limits = limits
        self.logger = logger
        self.send = send
    }

    /// Handles one item. Returns `false` when the connection must be closed.
    @discardableResult
    public func handle(_ item: InboundItem) async -> Bool {
        guard !isClosed else { return false }
        switch item {
        case .protocolError(let error):
            logger?(.protocolError(error.description))
            await emit(.error("Invalid Wyoming stream: \(error.description)", code: "protocol-error"))
            await cancelSTT()
            return false
        case .event(let event):
            do {
                try await handle(event)
                return !isClosed
            } catch {
                // Write failure: the client is gone.
                await close()
                return false
            }
        }
    }

    /// Closes the session and abandons any transcription in progress.
    public func close() async {
        isClosed = true
        await cancelSTT()
    }

    // MARK: - Dispatch

    private func handle(_ event: WyomingEvent) async throws {
        switch event.type {
        case WyomingEventType.describe:
            let description = await describer.currentDescription()
            try await sendEvent(description.infoEvent())
            logger?(.describeAnswered)
        case WyomingEventType.ping:
            var data: [String: JSONValue] = [:]
            if let text = event.data["text"] { data["text"] = text }
            try await sendEvent(WyomingEvent(type: WyomingEventType.pong, data: data))
        case WyomingEventType.transcribe:
            try await onTranscribe(event)
        case WyomingEventType.audioStart:
            try await onAudioStart(event)
        case WyomingEventType.audioChunk:
            try await onAudioChunk(event)
        case WyomingEventType.audioStop:
            try await onAudioStop()
        case WyomingEventType.synthesize:
            try await onSynthesize(event)
        default:
            // Wyoming spec: unknown events (e.g. select-program) are ignored.
            break
        }
    }

    // MARK: - STT

    private func onTranscribe(_ event: WyomingEvent) async throws {
        await cancelSTT()
        let language = event.data["language"]?.stringValue
        let description = await describer.currentDescription()
        guard description.supportsLanguage(language) else {
            sttState = .rejected
            try await sendEvent(.error(
                "Language \"\(language ?? "?")\" is not supported; this server is configured for \"\(description.language)\".",
                code: "unsupported-language"))
            return
        }
        sttState = .pending(language: language)
    }

    private func onAudioStart(_ event: WyomingEvent) async throws {
        guard let format = AudioFormat(data: event.data) else {
            await cancelSTT()
            sttState = .rejected
            try await sendEvent(.error("audio-start without valid rate/width/channels", code: "invalid-audio-format"))
            return
        }
        switch sttState {
        case .rejected:
            return
        case .streaming:
            // New stream without audio-stop: start over.
            await cancelSTT()
            try await startSTT(format: format)
        case .pending, .idle:
            try await startSTT(format: format)
        }
    }

    private func startSTT(format: AudioFormat) async throws {
        guard format.width == 2, (1...2).contains(format.channels), (8_000...48_000).contains(format.rate) else {
            sttState = .rejected
            try await sendEvent(.error(
                "Unsupported audio format (\(format)). Expected 16-bit PCM, 1 or 2 channels, 8 to 48 kHz.",
                code: "unsupported-audio-format"))
            return
        }
        let description = await describer.currentDescription()
        let requested: String?
        if case .pending(let language) = sttState { requested = language }
        else { requested = nil }
        guard description.supportsLanguage(requested) else {
            sttState = .rejected
            try await sendEvent(.error("The transcription language changed before audio was received.", code: "unsupported-language"))
            return
        }
        let transcriptLanguage = requested.flatMap { $0.isEmpty ? nil : $0 } ?? description.language
        do {
            let session = try await stt.beginTranscription(language: description.language, format: format)
            sttState = .streaming(session: session, format: format, language: transcriptLanguage, receivedBytes: 0, remainder: Data())
            audioMeter = AudioMeter()
            logger?(.transcriptionStarted(language: description.language, format: format))
        } catch {
            sttState = .rejected
            try await sendEvent(Self.errorEvent(for: error, defaultCode: "stt-unavailable"))
        }
    }

    private func onAudioChunk(_ event: WyomingEvent) async throws {
        if case .idle = sttState, let format = AudioFormat(data: event.data) {
            // Client without audio-start: implicit start with the chunk's format.
            try await startSTT(format: format)
        } else if case .pending = sttState, let format = AudioFormat(data: event.data) {
            try await startSTT(format: format)
        }
        guard case .streaming(let session, let format, let language, let received, let remainder) = sttState else {
            if case .rejected = sttState { return }
            try await sendEvent(.error("audio-chunk received outside a transcription", code: "unexpected-audio"))
            sttState = .rejected
            return
        }
        guard let payload = event.payload, !payload.isEmpty else { return }

        let total = received + payload.count
        if total > limits.maxTranscriptionSeconds * format.bytesPerSecond {
            await session.cancel()
            sttState = .rejected
            try await sendEvent(.error("Audio too long (more than \(limits.maxTranscriptionSeconds) s)", code: "audio-too-long"))
            return
        }
        // Only pass whole frames; keep the remainder for the next chunk.
        var pending = remainder
        pending.append(payload)
        let usable = pending.count - pending.count % format.bytesPerFrame
        let aligned = pending.prefix(usable)
        let rest = Data(pending.suffix(from: pending.startIndex + usable))
        sttState = .streaming(session: session, format: format, language: language, receivedBytes: total, remainder: rest)
        guard !aligned.isEmpty else { return }
        if format.width == 2 { audioMeter.append(Data(aligned)) }
        do {
            try await session.appendAudio(Data(aligned))
        } catch {
            await session.cancel()
            sttState = .rejected
            try await sendEvent(Self.errorEvent(for: error, defaultCode: "stt-failed"))
        }
    }

    private func onAudioStop() async throws {
        switch sttState {
        case .streaming(let session, let format, let language, let received, _):
            sttState = .idle
            logger?(.audioReceived(duration: Double(received) / Double(format.bytesPerSecond), format: format))
            if audioMeter.sampleCount > 0 {
                logger?(.audioLevel(peakDBFS: audioMeter.peakDBFS, rmsDBFS: audioMeter.rmsDBFS))
            }
            let started = Date()
            do {
                let text = try await session.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                try await sendEvent(.transcript(text, language: language))
                logger?(.transcriptSent(text: text, processingTime: Date().timeIntervalSince(started)))
            } catch let error as SendFailure {
                throw error
            } catch {
                try await sendEvent(Self.errorEvent(for: error, defaultCode: "stt-failed"))
            }
        case .rejected:
            sttState = .idle
        case .pending:
            sttState = .idle
            try await sendEvent(.error("audio-stop received without audio", code: "no-audio"))
        case .idle:
            // Stray audio-stop: ignored.
            break
        }
    }

    private func cancelSTT() async {
        if case .streaming(let session, _, _, _, _) = sttState {
            await session.cancel()
        }
        sttState = .idle
    }

    // MARK: - TTS

    private func onSynthesize(_ event: WyomingEvent) async throws {
        guard let rawText = event.data["text"]?.stringValue else {
            try await sendEvent(.error("synthesize without a text field", code: "invalid-request"))
            return
        }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            try await sendEvent(.error("Text to synthesize is empty", code: "empty-text"))
            return
        }
        guard text.count <= limits.maxSynthesisCharacters else {
            try await sendEvent(.error("Text too long (more than \(limits.maxSynthesisCharacters) characters)", code: "text-too-long"))
            return
        }
        let voice = event.data["voice"]?["name"]?.stringValue
        let language = event.data["voice"]?["language"]?.stringValue
        if let language {
            let description = await describer.currentDescription()
            if !description.supportsSynthesisLanguage(language) {
                try await sendEvent(.error("Language \"\(language)\" is not supported", code: "unsupported-language"))
                return
            }
        }
        logger?(.synthesisRequested(text: text, voice: voice))

        let started = Date()
        var format: AudioFormat?
        var pending = Data()
        var sentBytes = 0
        do {
            for try await output in tts.synthesize(text: text, voice: voice, language: language) {
                if isClosed { return }
                switch output {
                case .format(let f):
                    guard format == nil else { continue }
                    format = f
                    try await sendEvent(.audioStart(f))
                case .audio(let bytes):
                    guard let f = format else { continue }
                    pending.append(bytes)
                    let chunkBytes = limits.ttsFramesPerChunk * f.bytesPerFrame
                    while pending.count >= chunkBytes {
                        try await sendEvent(.audioChunk(f, audio: Data(pending.prefix(chunkBytes))))
                        sentBytes += chunkBytes
                        pending = Data(pending.dropFirst(chunkBytes))
                    }
                }
            }
        } catch let error as SendFailure {
            throw error
        } catch {
            try await sendEvent(Self.errorEvent(for: error, defaultCode: "tts-failed"))
            return
        }
        guard let f = format else {
            try await sendEvent(.error("Synthesis produced no audio", code: "tts-empty"))
            return
        }
        let tail = pending.count - pending.count % f.bytesPerFrame
        if tail > 0 {
            try await sendEvent(.audioChunk(f, audio: Data(pending.prefix(tail))))
            sentBytes += tail
        }
        try await sendEvent(.audioStop())
        logger?(.audioSent(
            duration: Double(sentBytes) / Double(f.bytesPerSecond), format: f,
            processingTime: Date().timeIntervalSince(started)))
    }

    // MARK: - Sending

    /// Write failure on the transport (client disconnected).
    struct SendFailure: Error {
        let underlying: Error
    }

    private func sendEvent(_ event: WyomingEvent) async throws {
        guard !isClosed else { throw SendFailure(underlying: CancellationError()) }
        let bytes: Data
        do {
            bytes = try WyomingEncoder.encode(event)
        } catch {
            // Should not happen: JSON values are built by this module.
            throw SendFailure(underlying: error)
        }
        do {
            try await send(bytes)
        } catch {
            throw SendFailure(underlying: error)
        }
        if event.type == WyomingEventType.error {
            logger?(.errorSent(
                code: event.data["code"]?.stringValue ?? "error",
                message: event.data["text"]?.stringValue ?? ""))
        }
    }

    /// Best-effort send used on error paths.
    private func emit(_ event: WyomingEvent) async {
        try? await sendEvent(event)
    }

    static func errorEvent(for error: Error, defaultCode: String) -> WyomingEvent {
        if let e = error as? VoiceServiceError {
            return .error(e.message, code: e.code)
        }
        return .error(String(describing: error), code: defaultCode)
    }
}
