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
