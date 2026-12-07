import Foundation
import WyomingKit

/// Serializes a Dot's 48 kHz mono playback, including the firmware's drain time.
@MainActor
final class EchoMusePlayback {
    private let socket: EchoMuseSocket
    private(set) var busy = false

    init(socket: EchoMuseSocket) { self.socket = socket }

    func play<Chunks: AsyncSequence>(_ chunks: Chunks, leadFrames: Int = 24,
                                     onStart: () -> Void = {}) async throws -> Bool where Chunks.Element == Data {
        guard !busy else { return false }
        try Task.checkCancellation()
        busy = true
        defer { busy = false }
        let frameSize = 4096
        let frameDuration = Double(frameSize) / 96000
        var pending = Data()
        var count = 0
        var started = ContinuousClock.now
        var drain = started
        var open = false

        func send(_ pcm: Data) async throws {
            if count == 0 { onStart() }
            let now = ContinuousClock.now
            if count == 0 { started = now }
            if count > leadFrames {
                let target = started.advanced(by: .seconds(Double(count - leadFrames) * frameDuration))
                // Synthesis can stall between chunks. Limit the queued tail even after a stall.
                let queueLimit = drain.advanced(by: .seconds(-Double(leadFrames) * frameDuration))
                try await Task.sleep(until: max(target, queueLimit), clock: .continuous)
            }
            try Task.checkCancellation()
            var frame = Data([0x02])
            frame.append(pcm)
            frame.append(Data(count: frameSize - pcm.count))
            open = true
            count += 1
            drain = max(drain, .now).advanced(by: .seconds(frameDuration))
            try await socket.sendBinary(frame)
        }

        do {
            for try await chunk in chunks {
                try Task.checkCancellation()
                pending.append(chunk)
                var offset = 0
                while pending.count - offset >= frameSize {
                    try await send(Data(pending[offset..<(offset + frameSize)]))
                    offset += frameSize
                }
                pending = Data(pending.dropFirst(offset))
            }
            if !pending.isEmpty { try await send(pending) }
            guard open else { return false }
            try await socket.sendBinary(Data([0x03]))
            open = false
            try await Task.sleep(until: max(drain, .now).advanced(by: .seconds(1)), clock: .continuous)
            return true
        } catch {
            if open { socket.endPlayback() }
            if count > 0 {
                // Use a fresh task so cancellation cannot skip the drain of already queued PCM.
                let deadline = max(drain, .now).advanced(by: .seconds(1))
                await Task { try? await Task.sleep(until: deadline, clock: .continuous) }.value
            }
            throw error
        }
    }

    static func speech(_ text: String, state: VoiceServiceState, language: String) async throws -> Data {
        let engine = AppleTextToSpeechEngine(state: state)
        let converter = StreamingConverter(outputFormat: PCM.avFormat(for: AudioFormat(rate: 48000, width: 2, channels: 1))!)
        var input: AudioFormat?
        var result = Data()
        for try await output in engine.synthesizeLocally(text: text, language: language) {
            try Task.checkCancellation()
            switch output {
            case .format(let format):
                input = format
            case .audio(let data):
                guard let input, let buffer = PCM.makeBuffer(pcm: data, format: input),
                      let converted = try converter.convert(buffer) else { continue }
                result.append(PCM.data(fromInt16Interleaved: converted))
                guard result.count < 90 * 96000 else { throw EchoMuseFailure("Local response audio is too long.") }
            }
        }
        try Task.checkCancellation()
        if let tail = try converter.flush() { result.append(PCM.data(fromInt16Interleaved: tail)) }
        return result
    }

    static func chunks(_ data: Data) -> AsyncStream<Data> {
        AsyncStream { continuation in
            continuation.yield(data)
            continuation.finish()
        }
    }

    static let chime: Data = {
        // Increase the chime level in PCM without altering the Dot's speaker volume.
        let framesPerBeat = 14_400 // 300 ms at 48 kHz, with 50 ms quiet between tones.
        let toneFrames = 12_000
        var samples = Data(capacity: 12 * framesPerBeat * MemoryLayout<Int16>.size)
        for beat in 0..<12 {
            let frequency = beat.isMultiple(of: 2) ? 880.0 : 1175.0
            for frame in 0..<framesPerBeat {
                let envelope = max(0, min(1, Double(frame) / 480, Double(toneFrames - frame) / 960))
                var sample = Int16(sin(Double(frame) * 2 * .pi * frequency / 48_000) * 28_000 * envelope).littleEndian
                withUnsafeBytes(of: &sample) { samples.append(contentsOf: $0) }
            }
        }
        return samples
    }()
}
