//
//  WyomingServerTests.swift
//  App-level tests (AVFoundation PCM conversions). The Wyoming protocol and
//  the TCP server are tested in the WyomingKit package (WyomingKitTests).
//

import AppKit
import AVFoundation
import Foundation
import Testing
import WyomingKit
@testable import WyomingServer

struct ESPHomeVoiceInteractionSensorTests {
    @Test func publishesAStableBinarySensorAndBothStates() throws {
        #expect(ESPHomeConnection.Message.listBinarySensor.rawValue == 12)
        #expect(ESPHomeConnection.Message.subscribeStates.rawValue == 20)
        #expect(ESPHomeConnection.Message.binarySensorState.rawValue == 21)

        let info = ESPHomeVoiceInteractionSensor.info().encoded
        let definition = try ESPHomeProtobuf(decoding: info)
        #expect(definition.bytes(1) == Data("wyoming_voice_interaction".utf8))
        #expect(definition.bytes(3) == Data("Wyoming voice interaction".utf8))
        #expect(info.range(of: Data([0x15, 0x4D, 0x59, 0x4F, 0x57])) != nil)
        #expect(ESPHomeVoiceInteractionSensor.state(false).encoded == Data([0x0D, 0x4D, 0x59, 0x4F, 0x57]))
        #expect(ESPHomeVoiceInteractionSensor.state(true).encoded == Data([0x0D, 0x4D, 0x59, 0x4F, 0x57, 0x10, 0x01]))
    }
}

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

    @Test func silenceThresholdKeepsExistingSettingsAndStaysOnTheMac() throws {
        let oldSettings = Data(#"{"wakeWordEnabled":false,"micGainDB":24}"#.utf8)
        var parameters = try JSONDecoder().decode(EchoMuseDotParameters.self, from: oldSettings)
        #expect(!parameters.wakeWordEnabled)
        #expect(parameters.micGainDB == 24)
        #expect(parameters.endOfSpeechThresholdDBFS == nil)
        #expect(parameters.endOfSpeechThresholdRMS == 0.006)

        let dotMessage = parameters.configuration as NSDictionary
        parameters.endOfSpeechThresholdDBFS = -40
        #expect(parameters.endOfSpeechThresholdRMS == 0.01)
        #expect(parameters.configuration as NSDictionary == dotMessage)
        let saved = try JSONEncoder().encode(parameters)
        #expect(try JSONDecoder().decode(EchoMuseDotParameters.self, from: saved) == parameters)

        parameters.endOfSpeechThresholdDBFS = -100
        #expect(parameters.displayedEndOfSpeechThresholdDBFS == -60)
        #expect(parameters.endOfSpeechThresholdRMS == 0.001)
        parameters.endOfSpeechThresholdDBFS = nil
        #expect(parameters.endOfSpeechThresholdRMS == 0.006)
    }

    @Test func noiseSuppressionAndCaptureLimitAreLocalAndBackwardsCompatible() throws {
        let oldSettings = Data(#"{"wakeWordEnabled":true}"#.utf8)
        var parameters = try JSONDecoder().decode(EchoMuseDotParameters.self, from: oldSettings)
        #expect(parameters.noiseSuppression == nil)
        #expect(parameters.speechDurationLimit == 25)
        let dotMessage = parameters.configuration as NSDictionary
        parameters.noiseSuppression = true
        parameters.maximumSpeechSeconds = 10
        #expect(parameters.speechDurationLimit == 10)
        #expect(parameters.configuration as NSDictionary == dotMessage)
        #expect(try JSONDecoder().decode(EchoMuseDotParameters.self, from: JSONEncoder().encode(parameters)) == parameters)
        parameters.maximumSpeechSeconds = 1
        #expect(parameters.speechDurationLimit == 5)
        parameters.maximumSpeechSeconds = 100
        #expect(parameters.speechDurationLimit == 25)
    }

    @Test func silenceDurationDefaultsAndStaysOnTheMac() throws {
        let oldSettings = Data(#"{"wakeWordEnabled":true}"#.utf8)
        var parameters = try JSONDecoder().decode(EchoMuseDotParameters.self, from: oldSettings)
        #expect(parameters.silenceDurationLimit == 1200)
        let dotMessage = parameters.configuration as NSDictionary
        parameters.maximumSilenceMilliseconds = 800
        #expect(parameters.silenceDurationLimit == 800)
        #expect(parameters.configuration as NSDictionary == dotMessage)
        #expect(try JSONDecoder().decode(EchoMuseDotParameters.self, from: JSONEncoder().encode(parameters)) == parameters)
        parameters.maximumSilenceMilliseconds = 0
        #expect(parameters.silenceDurationLimit == 400)
        parameters.maximumSilenceMilliseconds = 3000
        #expect(parameters.silenceDurationLimit == 2500)
    }

    @Test(arguments: [(1, 57), (40, 85), (100, 127)])
    func volumeFollowsEchoMuseButtonSteps(_ pair: (Int, Int)) {
        #expect(EchoMuseDotParameters(volume: pair.0).volumeLevel == pair.1)
    }
}

struct EchoMuseRegistrationDiagnosticsTests {
    @Test func logsDeviceReportedCapabilitiesAndOnlyKnownConfigurationFields() {
        let registration: [String: Any] = [
            "version": "2.19\nlocal", "board": "biscuit", "capabilities": ["speaker", "mic"],
            "token": "private-token",
        ]
        let reported = EchoMuseDiagnostics.registration(registration)
        #expect(reported.contains("firmware=2.19 local board=biscuit"))
        #expect(reported.contains("capabilities=mic,speaker"))
        #expect(!reported.contains("private-token"))

        let parameters = EchoMuseDotParameters(wakeSensitivity: 75, volume: 40, endOfSpeechThresholdDBFS: -40)
        var config = parameters.configuration
        config["owwOnDevice"] = "on"
        config["token"] = "private-token"
        let sent = EchoMuseDiagnostics.configurationSent(config, parameters: parameters, colors: .init())
        #expect(sent.contains("owwThreshold=0.25"))
        #expect(sent.contains("micGainDb=dot_setting"))
        #expect(sent.contains("speaker_level=85/127"))
        #expect(sent.contains("listening_ring=#00C880"))
        #expect(!sent.contains("private-token"))
        #expect(!sent.contains("silence_threshold"))
    }

    @Test func logsTheReceivedButtonPhaseEvenWithoutAnActiveAlarm() {
        let event: [String: Any] = ["clickType": 138, "down": true, "muted": false]
        #expect(EchoMuseDiagnostics.button(event) ==
                "button=action code=138 phase=pressed held_ms=unreported microphone_muted=false")
    }
}

@MainActor
struct EchoMuseAlarmOutputTests {
    @Test func onlyAnActionButtonTapStopsAnAlarm() {
        #expect(EchoMuseController.isActionTap(["clickType": 138, "down": false, "heldMs": 150]))
        #expect(EchoMuseController.isActionTap(["clickType": 138, "down": false]))
        #expect(!EchoMuseController.isActionTap(["clickType": 138, "down": true]))
        #expect(!EchoMuseController.isActionTap(["clickType": 138, "down": false, "heldMs": 750]))
        #expect(!EchoMuseController.isActionTap(["clickType": 115, "down": false]))
        #expect(!EchoMuseController.isActionTap(["clickType": 113, "down": false]))
        #expect(!EchoMuseController.isActionTap(["clickType": 138]))
    }

    @Test func voiceIndicatorsSendEveryLEDAndTheListeningFlag() throws {
        let message = EchoMuseRingColors.frameMessage(0x00C880, listening: true)
        #expect(message["type"] as? String == "leds")
        #expect(message["listening"] as? Bool == true)
        let leds = try #require(message["leds"] as? [[String: Int]])
        #expect(leds == (0..<12).map { ["id": $0, "r": 0, "g": 200, "b": 128] })
        #expect(EchoMuseRingColors.frameMessage(0)["listening"] as? Bool == false)
    }

    @Test func chimeUsesMoreOfThePCMRangeAndAlarmRingIsWhite() {
        let chime = EchoMusePlayback.chime
        let peak = chime.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 2).map {
                abs(Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))))
            }.max()
        }
        #expect((27_000...28_000).contains(peak ?? 0))
        #expect(chime.count == 12 * 14_400 * MemoryLayout<Int16>.size)
        for beat in 0..<12 {
            let gap = ((beat * 14_400 + 12_000) * 2)..<((beat + 1) * 14_400 * 2)
            #expect(chime[gap].allSatisfy { $0 == 0 })
        }
        #expect(EchoMuseRingColors.rgb(EchoMuseRingColors.alarm) == [255, 255, 255])
    }
}

@MainActor
struct WyomingWindowPresentationTests {
    @Test(arguments: WindowPresentation.Scene.allCases)
    func menuWindowsFloatAndOpenInTheActiveSpace(scene: WindowPresentation.Scene) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.hidesOnDeactivate = true
        window.collectionBehavior = [.managed, .canJoinAllSpaces]
        let reader = WindowPresentation.WindowReader.ReaderView(scene: scene)
        window.contentView?.addSubview(reader)
        #expect(window.level == .floating)
        #expect(!window.hidesOnDeactivate)
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(window.collectionBehavior.contains(.managed))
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

    @Test func playbackPeakSeparatesSilenceFromRealPCM() {
        #expect(PCM.peakInt16(Data()) == 0)
        #expect(PCM.peakInt16(Data(repeating: 0, count: 6)) == 0)
        #expect(PCM.peakInt16(Data([0x00, 0x40, 0x00, 0x80])) == 1)
        #expect(PCM.peakInt16(Data([0x00, 0x40])) == 0.5)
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
