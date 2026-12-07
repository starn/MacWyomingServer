import AVFoundation
import Foundation
import WyomingKit

/// Conversions between raw Wyoming PCM and `AVAudioPCMBuffer`.
enum PCM {
    static func peakInt16(_ data: Data) -> Double {
        data.withUnsafeBytes { bytes in
            var peak = 0
            for index in stride(from: 0, to: bytes.count - 1, by: 2) {
                let sample = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: Int16.self))
                peak = max(peak, abs(Int(sample)))
            }
            return Double(peak) / 32768
        }
    }

    /// AVFoundation format matching Wyoming PCM (16-bit interleaved integers, little-endian).
    static func avFormat(for format: AudioFormat) -> AVAudioFormat? {
        guard format.width == 2 else { return nil }
        return AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(format.rate),
            channels: AVAudioChannelCount(format.channels),
            interleaved: true)
    }

    /// Copies PCM bytes (whole frames) into an AVFoundation buffer.
    static func makeBuffer(pcm: Data, format: AudioFormat) -> AVAudioPCMBuffer? {
        guard let avFormat = avFormat(for: format) else { return nil }
        let frames = pcm.count / format.bytesPerFrame
        guard frames > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        let byteCount = frames * format.bytesPerFrame
        let audioBuffer = buffer.mutableAudioBufferList.pointee.mBuffers
        guard let destination = audioBuffer.mData else { return nil }
        pcm.withUnsafeBytes { raw in
            if let source = raw.baseAddress {
                destination.copyMemory(from: source, byteCount: byteCount)
            }
        }
        return buffer
    }

    /// Bytes of a 16-bit interleaved integer buffer.
    static func data(fromInt16Interleaved buffer: AVAudioPCMBuffer) -> Data {
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        let count = Int(buffer.frameLength) * bytesPerFrame
        let audioBuffer = buffer.audioBufferList.pointee.mBuffers
        guard count > 0, let source = audioBuffer.mData else { return Data() }
        return Data(bytes: source, count: min(count, Int(audioBuffer.mDataByteSize)))
    }

    /// In-memory WAV file (in-app preview, never written to disk).
    static func wav(pcm: Data, format: AudioFormat) -> Data {
        var out = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + pcm.count))
        out.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(format.channels))
        append(UInt32(format.rate))
        append(UInt32(format.bytesPerSecond))
        append(UInt16(format.bytesPerFrame))
        append(UInt16(format.width * 8))
        out.append(contentsOf: Array("data".utf8))
        append(UInt32(pcm.count))
        out.append(pcm)
        return out
    }
}

/// Streaming converter to a fixed output format. Handles resampling and keeps
/// state between calls (no clicks at buffer boundaries).
final class StreamingConverter {
    let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    init(outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
    }

    enum ConversionError: LocalizedError {
        case unsupported(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let s): return "Cannot convert audio: \(s)"
            case .failed(let s): return "Audio conversion failed: \(s)"
            }
        }
    }

    /// Converts a buffer; may return `nil` while the converter waits for more samples.
    func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        if buffer.format == outputFormat { return buffer }
        let converter = try converterFor(buffer.format)
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw ConversionError.failed("buffer allocation")
        }
        let supplied = SuppliedFlag()
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied.value {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied.value = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            throw ConversionError.failed(error?.localizedDescription ?? "unknown")
        }
        return output.frameLength > 0 ? output : nil
    }

    /// Drains samples held by the resampler at the end of the stream.
    func flush() throws -> AVAudioPCMBuffer? {
        guard let converter, let inputFormat else { return nil }
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(4096 * max(ratio, 1))) else {
            return nil
        }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        if status == .error {
            throw ConversionError.failed(error?.localizedDescription ?? "unknown")
        }
        return output.frameLength > 0 ? output : nil
    }

    private func converterFor(_ format: AVAudioFormat) throws -> AVAudioConverter {
        if let converter, inputFormat == format { return converter }
        guard let created = AVAudioConverter(from: format, to: outputFormat) else {
            throw ConversionError.unsupported("\(format) → \(outputFormat)")
        }
        converter = created
        inputFormat = format
        return created
    }
}

/// Flag shared with AVAudioConverter's input block (called synchronously).
private final class SuppliedFlag: @unchecked Sendable {
    var value = false
}
