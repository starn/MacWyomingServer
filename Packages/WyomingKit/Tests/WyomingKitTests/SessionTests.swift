import Foundation
import XCTest
@testable import WyomingKit

final class SessionTests: XCTestCase {
    let format16k = AudioFormat(rate: 16000, width: 2, channels: 1)

    private func makeHandler(
        stt: MockSTT = MockSTT(), tts: MockTTS = MockTTS(), sent: SentEvents,
        description: ServiceDescription = makeDescription(), limits: SessionLimits = SessionLimits()
    ) -> WyomingSessionHandler {
        WyomingSessionHandler(
            stt: stt, tts: tts, describer: StaticDescriptionProvider(description), limits: limits,
            send: { data in try sent.receive(data) })
    }

    private func run(_ handler: WyomingSessionHandler, _ events: [WyomingEvent]) async {
        for e in events { await handler.handle(.event(e)) }
    }

    // MARK: describe / info

    func testDescribeReturnsInfoWithSttAndTts() async throws {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        await run(handler, [WyomingEvent(type: "describe")])
        XCTAssertEqual(sent.types, ["info"])
        let info = try XCTUnwrap(sent.all.first?.data)
        let asr = try XCTUnwrap(info["asr"]?.arrayValue?.first)
        XCTAssertEqual(asr["installed"], true)
        XCTAssertEqual(asr["supports_transcript_streaming"], false)
        XCTAssertEqual(asr["models"]?.arrayValue?.first?["languages"], ["fr-FR"])
        let tts = try XCTUnwrap(info["tts"]?.arrayValue?.first)
        XCTAssertEqual(tts["installed"], true)
        XCTAssertEqual(tts["supports_synthesize_streaming"], false)
        let voice = try XCTUnwrap(tts["voices"]?.arrayValue?.first)
        XCTAssertEqual(voice["name"], "com.apple.voice.compact.fr-FR.Thomas")
        XCTAssertEqual(voice["languages"], ["fr-FR"])
        XCTAssertEqual(info["wake"], [])
        XCTAssertNil(info["satellite"], "Pas de satellite : HA doit charger les plateformes STT/TTS")
    }

    func testInfoReportsModelNotInstalled() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent, description: makeDescription(sttInstalled: false))
        await run(handler, [WyomingEvent(type: "describe")])
        let asr = sent.all.first?.data["asr"]?.arrayValue?.first
        XCTAssertEqual(asr?["installed"], false)
        XCTAssertEqual(asr?["models"]?.arrayValue?.first?["installed"], false)
    }

    func testPingPongAndUnknownEventsIgnored() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        await run(handler, [
            WyomingEvent(type: "select-program", data: ["name": "x"]),
            WyomingEvent(type: "ping", data: ["text": "abc"]),
        ])
        XCTAssertEqual(sent.types, ["pong"])
        XCTAssertEqual(sent.all.first?.data["text"], "abc")
    }

    // MARK: STT

    func testHomeAssistantSTTSequence() async throws {
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [
            WyomingEvent(type: "transcribe", data: ["language": "fr"]),
            .audioStart(format16k),
            .audioChunk(format16k, audio: pcm16(frames: 160)),
            .audioChunk(format16k, audio: pcm16(frames: 320)),
            .audioStop(),
        ])
        XCTAssertEqual(sent.types, ["transcript"])
        XCTAssertEqual(sent.all.first?.data["text"], "allume la lumière du salon")
        XCTAssertEqual(sent.all.first?.data["language"], "fr")
        XCTAssertEqual(stt.lastSession?.receivedBytes.count, 960)
        XCTAssertEqual(stt.formats, [format16k])
    }

    func testOddChunkSizesAreRealignedOnFrames() async {
        let stereo = AudioFormat(rate: 16000, width: 2, channels: 2)
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [
            WyomingEvent(type: "transcribe"),
            .audioStart(stereo),
            .audioChunk(stereo, audio: Data(repeating: 1, count: 7)),
            .audioChunk(stereo, audio: Data(repeating: 2, count: 5)),
            .audioChunk(stereo, audio: Data(repeating: 3, count: 3)),
            .audioStop(),
        ])
        // 15 octets reçus → 12 alignés sur des trames de 4 octets, 3 abandonnés (trame incomplète).
        XCTAssertEqual(stt.lastSession?.receivedBytes.count, 12)
        XCTAssertEqual(stt.lastSession?.receivedBytes, Data([1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2]))
        XCTAssertEqual(sent.types, ["transcript"])
    }

    func testTwoConsecutiveTranscriptionsOnSameConnection() async {
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        for _ in 0..<2 {
            await run(handler, [
                WyomingEvent(type: "transcribe", data: ["language": "fr-FR"]),
                .audioStart(format16k), .audioChunk(format16k, audio: pcm16(frames: 10)), .audioStop(),
            ])
        }
        XCTAssertEqual(sent.types, ["transcript", "transcript"])
    }

    func testUnsupportedLanguageRejectsAndIgnoresAudio() async {
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [
            WyomingEvent(type: "transcribe", data: ["language": "de-DE"]),
            .audioStart(format16k), .audioChunk(format16k, audio: pcm16(frames: 10)), .audioStop(),
        ])
        XCTAssertEqual(sent.types, ["error"])
        XCTAssertEqual(sent.all.first?.data["code"], "unsupported-language")
        XCTAssertNil(stt.lastSession)
    }

    func testUnsupportedAudioFormat() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        let f = AudioFormat(rate: 16000, width: 4, channels: 1)
        await run(handler, [WyomingEvent(type: "transcribe"), .audioStart(f), .audioChunk(f, audio: Data(count: 8)), .audioStop()])
        XCTAssertEqual(sent.types, ["error"])
        XCTAssertEqual(sent.all.first?.data["code"], "unsupported-audio-format")
    }

    func testModelNotInstalledError() async {
        let stt = MockSTT()
        stt.beginError = VoiceServiceError(code: "model-not-installed", message: "Installez le modèle")
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [WyomingEvent(type: "transcribe"), .audioStart(format16k), .audioStop()])
        XCTAssertEqual(sent.types, ["error"])
        XCTAssertEqual(sent.all.first?.data["code"], "model-not-installed")
    }

    func testChunkWithoutStartStartsImplicitly() async {
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [.audioChunk(format16k, audio: pcm16(frames: 4)), .audioStop()])
        XCTAssertEqual(sent.types, ["transcript"])
        XCTAssertEqual(stt.lastSession?.receivedBytes.count, 8)
    }

    func testAudioTooLongCancelsSession() async {
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent, limits: SessionLimits(maxTranscriptionSeconds: 1))
        await run(handler, [
            WyomingEvent(type: "transcribe"), .audioStart(format16k),
            .audioChunk(format16k, audio: pcm16(frames: 16000)),
            .audioChunk(format16k, audio: pcm16(frames: 1)),
            .audioChunk(format16k, audio: pcm16(frames: 1)),
            .audioStop(),
        ])
        XCTAssertEqual(sent.types, ["error"])
        XCTAssertEqual(sent.all.first?.data["code"], "audio-too-long")
        XCTAssertEqual(stt.lastSession?.wasCancelled, true)
    }

    func testFinishFailureSendsError() async {
        let stt = MockSTT()
        stt.failOnFinish = true
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [WyomingEvent(type: "transcribe"), .audioStart(format16k), .audioStop()])
        XCTAssertEqual(sent.types, ["error"])
    }

    func testCloseCancelsInFlightTranscription() async {
        let stt = MockSTT()
        let sent = SentEvents()
        let handler = makeHandler(stt: stt, sent: sent)
        await run(handler, [WyomingEvent(type: "transcribe"), .audioStart(format16k), .audioChunk(format16k, audio: pcm16(frames: 4))])
        await handler.close()
        XCTAssertEqual(stt.lastSession?.wasCancelled, true)
        let accepted = await handler.handle(.event(.audioStop()))
        XCTAssertFalse(accepted)
        XCTAssertEqual(sent.types, [])
    }

    func testProtocolErrorSendsErrorAndRequestsClose() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        let keepOpen = await handler.handle(.protocolError(.invalidHeaderJSON))
        XCTAssertFalse(keepOpen)
        XCTAssertEqual(sent.all.first?.data["code"], "protocol-error")
    }

    func testSendFailureClosesSession() async {
        let sent = SentEvents()
        sent.failWrites = true
        let handler = makeHandler(sent: sent)
        let keepOpen = await handler.handle(.event(WyomingEvent(type: "describe")))
        XCTAssertFalse(keepOpen)
    }

    // MARK: TTS

    func testSynthesizeSequenceAndRechunking() async throws {
        let sent = SentEvents()
        let handler = makeHandler(tts: MockTTS(frames: 2_500), sent: sent)
        await run(handler, [WyomingEvent(type: "synthesize", data: ["text": "Bonjour", "voice": ["name": "x"]])])
        XCTAssertEqual(sent.types.first, "audio-start")
        XCTAssertEqual(sent.types.last, "audio-stop")
        let start = try XCTUnwrap(sent.all.first)
        XCTAssertEqual(AudioFormat(data: start.data), AudioFormat(rate: 22050, width: 2, channels: 1))
        let chunks = sent.all.filter { $0.type == "audio-chunk" }
        XCTAssertEqual(chunks.map { $0.payload?.count ?? 0 }, [2048, 2048, 904])
        var all = Data()
        for c in chunks {
            XCTAssertEqual(AudioFormat(data: c.data), AudioFormat(rate: 22050, width: 2, channels: 1))
            all.append(c.payload ?? Data())
        }
        // Les échantillons sont intacts et dans l'ordre malgré le découpage au milieu d'un échantillon.
        let samples = all.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Int16(littleEndian: $0) }
        XCTAssertEqual(samples, (0..<2_500).map { Int16($0) })
    }

    func testSynthesizeEmptyText() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        await run(handler, [WyomingEvent(type: "synthesize", data: ["text": "   "])])
        XCTAssertEqual(sent.types, ["error"])
        XCTAssertEqual(sent.all.first?.data["code"], "empty-text")
    }

    func testSynthesizeFailureAfterStart() async {
        let sent = SentEvents()
        let handler = makeHandler(tts: MockTTS(failAfterFormat: true), sent: sent)
        await run(handler, [WyomingEvent(type: "synthesize", data: ["text": "x"])])
        XCTAssertEqual(sent.types, ["audio-start", "error"])
        XCTAssertEqual(sent.all.last?.data["code"], "tts-failed")
    }

    func testSynthesizeNoAudio() async {
        let sent = SentEvents()
        let handler = makeHandler(tts: MockTTS(produceNothing: true), sent: sent)
        await run(handler, [WyomingEvent(type: "synthesize", data: ["text": "x"])])
        XCTAssertEqual(sent.types, ["error"])
    }

    func testSynthesizeWrongLanguage() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        await run(handler, [WyomingEvent(type: "synthesize", data: ["text": "x", "voice": ["language": "en-US"]])])
        XCTAssertEqual(sent.all.first?.data["code"], "unsupported-language")
    }

    func testCanadianSpeechModelAcceptsFrenchPipelineAndSeparateSynthesisLocale() async {
        let sent = SentEvents()
        let logged = LoggedEvents()
        let description = ServiceDescription(
            appName: "Wyoming Server", appVersion: "1", language: "fr-CA", sttInstalled: true,
            voices: [VoiceDescription(id: "server-default", displayName: "Server default", language: "fr-CA",
                                      languageAliases: ["fr-FR", "en-US"])],
            transcriptionLanguageAliases: ["fr", "fr-FR", "en-US"])
        let handler = WyomingSessionHandler(
            stt: MockSTT(), tts: MockTTS(), describer: StaticDescriptionProvider(description),
            logger: { logged.append($0) }, send: { try sent.receive($0) })
        await run(handler, [
            WyomingEvent(type: "describe"),
            WyomingEvent(type: "transcribe", data: ["language": "fr-FR"]),
            .audioStart(format16k), .audioChunk(format16k, audio: pcm16(frames: 160)), .audioStop(),
            WyomingEvent(type: "synthesize", data: ["text": "Hello", "voice": ["name": "server-default", "language": "en-US"]]),
        ])

        let info = sent.all.first?.data
        XCTAssertEqual(info?["asr"]?.arrayValue?.first?["models"]?.arrayValue?.first?["languages"], ["fr-CA", "fr", "fr-FR"])
        XCTAssertEqual(info?["tts"]?.arrayValue?.first?["voices"]?.arrayValue?.first?["languages"], ["fr-CA", "en-US", "fr-FR"])
        XCTAssertTrue(logged.all.contains(.transcriptionStarted(language: "fr-CA", format: format16k)))
        XCTAssertEqual(sent.all.first { $0.type == "transcript" }?.data["language"], "fr-FR")
        XCTAssertEqual(sent.types.last, "audio-stop")
    }

    func testDescribeThenSTTThenTTSOnOneConnection() async {
        let sent = SentEvents()
        let handler = makeHandler(sent: sent)
        await run(handler, [
            WyomingEvent(type: "describe"),
            WyomingEvent(type: "transcribe"), .audioStart(format16k), .audioChunk(format16k, audio: pcm16(frames: 2)), .audioStop(),
            WyomingEvent(type: "synthesize", data: ["text": "ok"]),
        ])
        XCTAssertEqual(sent.types.prefix(3), ["info", "transcript", "audio-start"])
        XCTAssertEqual(sent.types.last, "audio-stop")
    }

    func testConcurrentSessionsAreIndependent() async {
        let stt = MockSTT()
        let results = await withTaskGroup(of: [String].self) { group in
            for i in 0..<8 {
                group.addTask {
                    let sent = SentEvents()
                    let handler = WyomingSessionHandler(
                        stt: stt, tts: MockTTS(), describer: StaticDescriptionProvider(makeDescription()),
                        send: { try sent.receive($0) })
                    let f = AudioFormat(rate: 16000, width: 2, channels: 1)
                    let events: [WyomingEvent] = i.isMultiple(of: 2)
                        ? [WyomingEvent(type: "transcribe"), .audioStart(f), .audioChunk(f, audio: pcm16(frames: 100)), .audioStop()]
                        : [WyomingEvent(type: "synthesize", data: ["text": "salut"])]
                    for e in events { await handler.handle(.event(e)) }
                    return sent.types
                }
            }
            var all: [[String]] = []
            for await r in group { all.append(r) }
            return all
        }
        XCTAssertEqual(results.count, 8)
        XCTAssertEqual(results.filter { $0 == ["transcript"] }.count, 4)
        XCTAssertEqual(results.filter { $0.first == "audio-start" && $0.last == "audio-stop" }.count, 4)
    }

    // MARK: Logging

    func testLogEventsForSTTAndTTS() async {
        let logged = LoggedEvents()
        let sent = SentEvents()
        let handler = WyomingSessionHandler(
            stt: MockSTT(), tts: MockTTS(frames: 2_205), describer: StaticDescriptionProvider(makeDescription()),
            logger: { logged.append($0) }, send: { try sent.receive($0) })
        await run(handler, [
            WyomingEvent(type: "describe"),
            WyomingEvent(type: "transcribe"), .audioStart(format16k), .audioChunk(format16k, audio: pcm16(frames: 48_000)), .audioStop(),
            WyomingEvent(type: "synthesize", data: ["text": "Il est midi", "voice": ["name": "v1"]]),
            WyomingEvent(type: "transcribe", data: ["language": "de"]),
        ])
        let events = logged.all
        XCTAssertEqual(events.first, .describeAnswered)
        XCTAssertTrue(events.contains(.transcriptionStarted(language: "fr-FR", format: format16k)))
        XCTAssertTrue(events.contains(.audioReceived(duration: 3.0, format: format16k)), "48 000 frames at 16 kHz = 3 s")
        XCTAssertTrue(events.contains { if case .transcriptSent(let text, _) = $0 { return text == "allume la lumière du salon" }; return false })
        XCTAssertTrue(events.contains(.synthesisRequested(text: "Il est midi", voice: "v1")))
        XCTAssertTrue(events.contains { if case .audioSent(let d, let f, _) = $0 { return abs(d - 0.1) < 0.001 && f.rate == 22_050 }; return false })
        XCTAssertTrue(events.contains { if case .errorSent(let code, _) = $0 { return code == "unsupported-language" }; return false })
    }

    func testAudioLevelLogged() async {
        // Signal nul : silence numérique.
        let logged = LoggedEvents()
        let handler = WyomingSessionHandler(
            stt: MockSTT(), tts: MockTTS(), describer: StaticDescriptionProvider(makeDescription()),
            logger: { logged.append($0) }, send: { _ in })
        await run(handler, [
            WyomingEvent(type: "transcribe"), .audioStart(format16k),
            .audioChunk(format16k, audio: Data(count: 3_200)), .audioStop(),
        ])
        XCTAssertTrue(logged.all.contains(.audioLevel(peakDBFS: -120, rmsDBFS: -120)))

        // Onde carrée d'amplitude 16384 : pic = RMS = 20·log10(0,5) ≈ -6,02 dBFS.
        var square = Data()
        for i in 0..<1_600 {
            let v: Int16 = i.isMultiple(of: 2) ? 16_384 : -16_384
            withUnsafeBytes(of: v.littleEndian) { square.append(contentsOf: $0) }
        }
        let logged2 = LoggedEvents()
        let handler2 = WyomingSessionHandler(
            stt: MockSTT(), tts: MockTTS(), describer: StaticDescriptionProvider(makeDescription()),
            logger: { logged2.append($0) }, send: { _ in })
        // Découpage au milieu d'un échantillon : le reste doit être compté au bloc suivant.
        await run(handler2, [
            WyomingEvent(type: "transcribe"), .audioStart(format16k),
            .audioChunk(format16k, audio: square.prefix(1_001)), .audioChunk(format16k, audio: square.dropFirst(1_001)),
            .audioStop(),
        ])
        let level = logged2.all.compactMap { event -> (Double, Double)? in
            if case .audioLevel(let peak, let rms) = event { return (peak, rms) }
            return nil
        }.first
        XCTAssertNotNil(level)
        XCTAssertEqual(level?.0 ?? 0, -6.0206, accuracy: 0.001)
        XCTAssertEqual(level?.1 ?? 0, -6.0206, accuracy: 0.001)
    }

    func testAudioMeter() {
        var meter = AudioMeter()
        XCTAssertEqual(meter.peakDBFS, -120)
        XCTAssertEqual(meter.rmsDBFS, -120)
        meter.append(Data([0x00, 0x80])) // -32768
        XCTAssertEqual(meter.sampleCount, 1)
        XCTAssertEqual(meter.peakDBFS, 0, accuracy: 1e-9)
    }

    // MARK: Langues & adresses

    func testLanguageMatching() {
        let d = makeDescription()
        XCTAssertTrue(d.supportsLanguage("fr"))
        XCTAssertTrue(d.supportsLanguage("fr_FR"))
        XCTAssertTrue(d.supportsLanguage("FR-ca"))
        XCTAssertTrue(d.supportsLanguage(nil))
        XCTAssertFalse(d.supportsLanguage("en-US"))
    }

    func testAddressPolicy() {
        let local = NetworkAddressPolicy()
        XCTAssertTrue(local.allows(addressBytes: [127, 0, 0, 1]))
        XCTAssertTrue(local.allows(addressBytes: [192, 168, 1, 20]))
        XCTAssertTrue(local.allows(addressBytes: [10, 0, 0, 5]))
        XCTAssertTrue(local.allows(addressBytes: [172, 20, 0, 5]))
        XCTAssertFalse(local.allows(addressBytes: [172, 32, 0, 5]))
        XCTAssertFalse(local.allows(addressBytes: [8, 8, 8, 8]))
        XCTAssertTrue(local.allows(addressBytes: NetworkAddressPolicy.parse("::ffff:192.168.0.2")!))
        XCTAssertFalse(local.allows(addressBytes: NetworkAddressPolicy.parse("::ffff:1.2.3.4")!))
        XCTAssertTrue(local.allows(addressBytes: NetworkAddressPolicy.parse("fe80::1%en0")!))
        XCTAssertTrue(local.allows(addressBytes: NetworkAddressPolicy.parse("fd12:3456::1")!))
        XCTAssertTrue(local.allows(addressBytes: NetworkAddressPolicy.parse("::1")!))
        XCTAssertFalse(local.allows(addressBytes: NetworkAddressPolicy.parse("2001:db8::1")!))

        let list = NetworkAddressPolicy(mode: .allowList, allowedAddresses: ["192.168.1.50"])
        XCTAssertTrue(list.allows(addressBytes: [192, 168, 1, 50]))
        XCTAssertFalse(list.allows(addressBytes: [192, 168, 1, 51]))
        XCTAssertTrue(list.allows(addressBytes: [127, 0, 0, 1]))
        XCTAssertNil(NetworkAddressPolicy.parse("192.168.1"))
        XCTAssertNil(NetworkAddressPolicy.parse("1::2::3"))
    }
}
