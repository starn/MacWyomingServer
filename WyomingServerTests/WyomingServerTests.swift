//
//  WyomingServerTests.swift
//  App-level tests (AVFoundation PCM conversions). The Wyoming protocol and
//  the TCP server are tested in the WyomingKit package (WyomingKitTests).
//

import AVFoundation
import Foundation
import Testing
import WyomingKit
@testable import WyomingServer

struct VoiceServiceLanguageTests {
    @Test func publishesFrenchRegionalAliasesAndKeepsStableVoiceAcrossSelections() {
        let state = VoiceServiceState(appName: "Wyoming Server", appVersion: "1")
        let voices = [
            VoiceOption(id: "ca", name: "Amélie", language: "fr-CA", quality: "Standard"),
            VoiceOption(id: "en", name: "Samantha", language: "en-US", quality: "Standard"),
        ]
        state.update(language: "fr-CA", sttInstalled: true, voices: voices, selectedVoiceID: "ca")
        let before = state.snapshot()
        state.update(language: "fr-CA", sttInstalled: true, voices: voices, selectedVoiceID: "en")
        #expect(state.snapshot() == before)
        #expect(before.transcriptionLanguageAliases.contains("fr-FR"))
        #expect(before.transcriptionLanguageAliases.contains("fr"))
        #expect(!before.transcriptionLanguageAliases.contains("en-US"))
        #expect(before.voices.first?.id == "server-default")
        #expect(before.voices.first?.languageAliases.contains("fr-FR") == true)
        #expect(before.voices.first?.languageAliases.contains("en-US") == true)
    }
}

struct ESPHomeAssistErrorTests {
    private func eventData(_ name: String, _ value: String) -> Data {
        var pair = ESPHomeProtobuf()
        pair.string(1, name)
        pair.string(2, value)
        return pair.encoded
    }

    @Test func findsErrorCodeWhenMessageFollowsItOnTheWire() throws {
        var event = ESPHomeProtobuf()
        event.bytes(2, eventData("code", "tts-not-supported"))
        let message = eventData("message", "Detailed Home Assistant error")
        event.bytes(2, message)

        let decoded = try ESPHomeProtobuf(decoding: event.encoded)
        #expect(decoded.assistErrorCode == "tts-not-supported")
        #expect(decoded.bytes(2) == message)
    }

    @Test func ignoresFreeFormErrorMessagesAndMalformedCodes() throws {
        var event = ESPHomeProtobuf()
        event.bytes(2, eventData("message", "stt-provider-missing"))
        event.bytes(2, eventData("code", "invalid\ncode"))

        #expect(try ESPHomeProtobuf(decoding: event.encoded).assistErrorCode == nil)
    }
}

@MainActor
struct LogStoreTests {
    @Test func rotationKeepsTheNewestEventsInOrderAcrossMultipleWraps() {
        let store = LogStore()
        let total = LogStore.capacity * 3 + 17
        for index in 0..<total { store.warning("Event \(index)") }

        let expected = (total - LogStore.capacity..<total).map { "Event \($0)" }
        #expect(store.entries.map(\.message) == expected)
        #expect(store.text.split(separator: "\n").count == LogStore.capacity)
        #expect(store.text.hasSuffix("Event \(total - 1)"))

        store.clear()
        #expect(store.entries.isEmpty)
        #expect(store.text.isEmpty)
        store.error("After clearing")
        #expect(store.entries.map(\.message) == ["After clearing"])
    }

    @Test func longUnicodeMessagesStayWithinTheByteBudget() {
        let store = LogStore()
        let exact = String(repeating: "a", count: LogStore.messageByteLimit)
        store.warning(exact)
        store.error(String(repeating: "🟢", count: LogStore.messageByteLimit))
        let entries = store.entries

        #expect(entries.first?.message == exact)
        let bounded = entries.last?.message ?? ""
        #expect(bounded.hasSuffix("…"))
        #expect(bounded.utf8.count <= LogStore.messageByteLimit)
        #expect(!bounded.contains("\u{FFFD}"))
    }
}

struct EchoMuseDotParametersTests {
    @Test func unsetParametersPreserveDotSettings() {
        let parameters = EchoMuseDotParameters()
        #expect(Set(parameters.configuration.keys) == ["type", "wakeWordEnabled"])
        #expect(parameters.volumeLevel == nil)
    }

    @Test func configurationPreservesFalseAndZeroAndInvertsSensitivity() {
        let parameters = EchoMuseDotParameters(wakeWordEnabled: false, wakeSensitivity: 80, wakeSound: false,
                                              volume: 0, micGainDB: 0, echoCancellation: false)
        let message = parameters.configuration
        #expect(message["wakeWordEnabled"] as? Bool == false)
        #expect(message["owwThreshold"] as? Double == 0.2)
        #expect(message["wakeSound"] as? Bool == false)
        #expect(message["micGainDb"] as? Int == 0)
        #expect(message["aecEnabled"] as? Bool == false)
        #expect(parameters.volumeLevel == 0)
    }

    @Test(arguments: [(1, 57), (40, 85), (100, 127)])
    func volumeFollowsEchoMuseButtonSteps(_ pair: (Int, Int)) {
        #expect(EchoMuseDotParameters(volume: pair.0).volumeLevel == pair.1)
    }
}

struct PCMConversionTests {
    let mono16k = AudioFormat(rate: 16_000, width: 2, channels: 1)

    private func ramp(frames: Int) -> Data {
        var pcm = Data()
        for i in 0..<frames {
            withUnsafeBytes(of: Int16(truncatingIfNeeded: i * 37).littleEndian) { pcm.append(contentsOf: $0) }
        }
        return pcm
    }

    @Test func wavHeaderDescribesRealFormat() {
        let pcm = ramp(frames: 1_600)
        let wav = PCM.wav(pcm: pcm, format: AudioFormat(rate: 22_050, width: 2, channels: 1))
        #expect(wav.count == 44 + pcm.count)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        let rate = wav.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        #expect(UInt32(littleEndian: rate) == 22_050)
    }

    @Test func wyomingBytesRoundTripThroughAVAudioPCMBuffer() throws {
        let pcm = ramp(frames: 480)
        let buffer = try #require(PCM.makeBuffer(pcm: pcm, format: mono16k))
        #expect(buffer.frameLength == 480)
        #expect(buffer.format.sampleRate == 16_000)
        #expect(PCM.data(fromInt16Interleaved: buffer) == pcm)
    }

    @Test func partialFrameIsDropped() throws {
        let buffer = try #require(PCM.makeBuffer(pcm: Data(count: 5), format: mono16k))
        #expect(buffer.frameLength == 2)
    }

    @Test func unsupportedSampleWidth() {
        #expect(PCM.avFormat(for: AudioFormat(rate: 16_000, width: 4, channels: 1)) == nil)
    }

    @Test func streamingResampleKeepsDuration() throws {
        let target = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let converter = StreamingConverter(outputFormat: target)
        var produced: AVAudioFrameCount = 0
        // 10 blocks of 1,600 frames at 16 kHz = 1 s.
        for _ in 0..<10 {
            let buffer = try #require(PCM.makeBuffer(pcm: ramp(frames: 1_600), format: mono16k))
            produced += try converter.convert(buffer)?.frameLength ?? 0
        }
        produced += try converter.flush()?.frameLength ?? 0
        #expect(abs(Int(produced) - 48_000) < 256)
    }
}
