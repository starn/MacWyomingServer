import Foundation
import Testing
@testable import WyomingServer

struct PCMNoiseSuppressorTests {
    @Test func attenuatesSteadyNoiseAndRetainsAStrongerSignal() {
        let suppressor = PCMNoiseSuppressor()
        let hum = block(voiceAmplitude: 0)
        var quiet = Data()
        for _ in 0..<45 {
            quiet = suppressor.process(hum)
        }
        #expect(quiet.count == hum.count)
        #expect(PCM.peakInt16(quiet) < PCM.peakInt16(hum) * 0.25)

        let voice = block(voiceAmplitude: 3500)
        _ = suppressor.process(voice)
        let filteredVoice = suppressor.process(voice)
        #expect(filteredVoice.count == voice.count)
        #expect(PCM.peakInt16(filteredVoice) > PCM.peakInt16(voice) * 0.85)
    }

    @Test func preservesSilentOrMalformedInputWithoutAddingSamples() {
        let suppressor = PCMNoiseSuppressor()
        #expect(suppressor.process(Data()).isEmpty)
        let odd = Data([0, 1, 2])
        #expect(suppressor.process(odd) == odd)
        let silence = Data(count: 5120)
        #expect(suppressor.process(silence) == silence)
    }

    private func block(voiceAmplitude: Double) -> Data {
        var data = Data()
        for index in 0..<1600 {
            let time = Double(index) / 16_000
            let hum = 900 * sin(2 * Double.pi * 120 * time)
            let voice = voiceAmplitude * sin(2 * Double.pi * 900 * time)
            let sample = Int16(hum + voice).littleEndian
            withUnsafeBytes(of: sample) { data.append(contentsOf: $0) }
        }
        return data
    }
}
