import AVFoundation
import Foundation
import WyomingKit

/// Records the Mac's microphone for the end-to-end test, converted on the fly to the
/// format Home Assistant sends over Wyoming: 16 kHz, 16-bit, mono PCM.
/// Audio is kept in memory only, for the duration of one test.
final class MicrophoneRecorder: @unchecked Sendable {
    enum RecorderError: LocalizedError {
        case permissionDenied
        case noInput

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "Microphone access is denied. Allow it in System Settings > Privacy & Security > Microphone."
            case .noInput:
                return "No microphone input is available."
            }
        }
    }

    /// Format sent to the server (same as Home Assistant).
    static let wyomingFormat = AudioFormat(rate: 16_000, width: 2, channels: 1)
    /// Safety limit for one recording.
    static let maxDuration: TimeInterval = 60

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var converter: StreamingConverter?
    private var pcm = Data()
    private var currentLevel: Float = 0
    private var isRunning = false

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    func start() throws {
        guard let target = PCM.avFormat(for: Self.wyomingFormat) else { throw RecorderError.noInput }
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw RecorderError.noInput }

        lock.lock()
        pcm = Data()
        currentLevel = 0
        converter = StreamingConverter(outputFormat: target)
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 4_096, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        lock.lock()
        isRunning = true
        lock.unlock()
    }

    /// Stops recording and returns the 16 kHz mono PCM captured.
    func stop() -> Data {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        lock.unlock()
        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        lock.lock()
        defer { lock.unlock() }
        if let tail = try? converter?.flush() {
            pcm.append(PCM.data(fromInt16Interleaved: tail))
        }
        converter = nil
        let result = pcm
        pcm = Data()
        return result
    }

    /// Seconds of audio captured so far.
    var duration: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Double(pcm.count) / Double(Self.wyomingFormat.bytesPerSecond)
    }

    /// Recent input level, 0…1, for the meter.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentLevel
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        let level = Self.rmsLevel(buffer)
        lock.lock()
        defer { lock.unlock() }
        guard isRunning, let converter else { return }
        currentLevel = level
        if let converted = try? converter.convert(buffer) {
            pcm.append(PCM.data(fromInt16Interleaved: converted))
        }
    }

    private static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<count {
            let sample = channel[i]
            sum += sample * sample
        }
        let rms = (sum / Float(count)).squareRoot()
        // Rough perceptual scaling: -50 dB → 0, 0 dB → 1.
        let db = 20 * log10(max(rms, 0.000_01))
        return max(0, min(1, (db + 50) / 50))
    }
}
