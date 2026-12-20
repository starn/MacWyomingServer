import AVFoundation
import AudioToolbox
import Foundation
import WyomingKit

/// Incremental PCM WAV parser + pull-based resampler, used serially by the media reader.
/// HA/MA transcode source codecs into the advertised WAV format; the Mac needs no compressed codecs.
final class EchoMuseAudioStreamDecoder {
    private struct Packet {
        let data: Data
    }

    private var parser: AudioFileStreamID?
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var packets: [Packet] = []
    private var packetIndex = 0
    private var queuedBytes = 0
    private var headerBytes = 0
    private var callbackError: Error?
    private var ended = false
    private var drained = false
    private let outputFormat = PCM.avFormat(for: AudioFormat(rate: 48000, width: 2, channels: 1))!

    init() throws {
        let status = AudioFileStreamOpen(Unmanaged.passUnretained(self).toOpaque(), { context, stream, property, _ in
            let decoder = Unmanaged<EchoMuseAudioStreamDecoder>.fromOpaque(context).takeUnretainedValue()
            if property == kAudioFileStreamProperty_ReadyToProducePackets {
                do { try decoder.configure(stream) } catch { decoder.callbackError = error }
            }
        }, { context, byteCount, packetCount, data, descriptions in
            let decoder = Unmanaged<EchoMuseAudioStreamDecoder>.fromOpaque(context).takeUnretainedValue()
            do { try decoder.receive(byteCount: byteCount, packetCount: packetCount, data: data, descriptions: descriptions) }
            catch { decoder.callbackError = error }
        }, 0, &parser)
        guard status == noErr else { throw EchoMuseFailure("Cannot open the audio stream parser.") }
    }

    deinit { if let parser { AudioFileStreamClose(parser) } }

    func append(_ data: Data) throws {
        guard !ended, let parser, data.count <= 16 * 1024 else { throw EchoMuseFailure("Invalid audio stream chunk.") }
        if converter == nil {
            headerBytes += data.count
            guard headerBytes <= 2 * 1024 * 1024 else { throw EchoMuseFailure("Audio stream header is too large.") }
        }
        let status = data.withUnsafeBytes { AudioFileStreamParseBytes(parser, UInt32($0.count), $0.baseAddress, []) }
        if let callbackError { throw callbackError }
        guard status == noErr else { throw EchoMuseFailure("Unsupported or damaged audio stream.") }
    }

    func finish() throws {
        guard !ended, let parser else { return }
        let status = AudioFileStreamParseBytes(parser, 0, nil, [])
        ended = true
        if let callbackError { throw callbackError }
        guard status == noErr, converter != nil else { throw EchoMuseFailure("Incomplete audio stream.") }
    }

    func nextPCM() throws -> Data? {
        guard !drained, let converter, let inputFormat else { return nil }
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096) else {
            throw EchoMuseFailure("Cannot allocate stream output.")
        }
        var supplied: AVAudioBuffer?
        var inputError: Error?
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { requestedPackets, state in
            guard self.packetIndex < self.packets.count else {
                state.pointee = self.ended ? .endOfStream : .noDataNow
                return nil
            }
            do {
                let packet = self.packets[self.packetIndex]
                // A PCM packet is one frame; never exceed the converter's request.
                let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
                let frames = min(Int(requestedPackets), packet.data.count / bytesPerFrame)
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)),
                      let destination = buffer.mutableAudioBufferList.pointee.mBuffers.mData else {
                    throw EchoMuseFailure("Cannot allocate stream input.")
                }
                buffer.frameLength = AVAudioFrameCount(frames)
                let byteCount = frames * bytesPerFrame
                packet.data.withUnsafeBytes { destination.copyMemory(from: $0.baseAddress!, byteCount: byteCount) }
                if byteCount < packet.data.count {
                    self.packets[self.packetIndex] = Packet(data: Data(packet.data.dropFirst(byteCount)))
                    self.queuedBytes -= byteCount
                } else { self.consumePacket() }
                supplied = buffer // Keep the input storage alive throughout the conversion callback.
                state.pointee = .haveData
                return buffer
            } catch {
                inputError = error
                state.pointee = .noDataNow
                return nil
            }
        }
        withExtendedLifetime(supplied) {}
        if let inputError { throw inputError }
        guard status != .error else { throw EchoMuseFailure("Cannot decode the audio stream.") }
        if status == .endOfStream { drained = true }
        if packetIndex > 0 { packets.removeFirst(packetIndex); packetIndex = 0 }
        return output.frameLength > 0 ? PCM.data(fromInt16Interleaved: output) : nil
    }

    private func consumePacket() {
        queuedBytes -= packets[packetIndex].data.count
        packetIndex += 1
    }

    private func configure(_ stream: AudioFileStreamID) throws {
        guard converter == nil else { return }
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: description))
        guard AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_DataFormat, &size, &description) == noErr,
              description.mFormatID == kAudioFormatLinearPCM,
              (1...2).contains(description.mChannelsPerFrame), (8000...192000).contains(description.mSampleRate),
              description.mFramesPerPacket == 1, description.mBytesPerFrame > 0, description.mBytesPerFrame <= 16,
              description.mBytesPerPacket == description.mBytesPerFrame,
              description.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              let format = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: format, to: outputFormat) else {
            throw EchoMuseFailure("Streaming requires PCM WAV; use Home Assistant or Music Assistant transcoding.")
        }
        inputFormat = format
        self.converter = converter
    }

    private func receive(byteCount: UInt32, packetCount: UInt32, data: UnsafeRawPointer,
                         descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?) throws {
        guard callbackError == nil, let inputFormat, packetCount > 0 else { return }
        guard byteCount <= 512 * 1024, queuedBytes + Int(byteCount) <= 512 * 1024 else {
            throw EchoMuseFailure("Audio packet buffer is full.")
        }
        func enqueue(offset: Int, bytes: Int) throws {
            guard offset >= 0, bytes > 0, offset <= Int(byteCount), bytes <= Int(byteCount) - offset else { throw EchoMuseFailure("Invalid audio packet.") }
            packets.append(Packet(data: Data(bytes: data.advanced(by: offset), count: bytes)))
            queuedBytes += bytes
        }
        if let descriptions {
            guard packetCount <= 16384 else { throw EchoMuseFailure("Too many audio packets.") }
            for i in 0..<Int(packetCount) {
                let p = descriptions[i]
                try enqueue(offset: Int(p.mStartOffset), bytes: Int(p.mDataByteSize))
            }
        } else {
            let packetBytes = Int(inputFormat.streamDescription.pointee.mBytesPerPacket)
            guard packetBytes > 0, Int(packetCount) <= Int(byteCount) / packetBytes else {
                throw EchoMuseFailure("Invalid constant-size audio packets.")
            }
            let step = min(4096, Int(packetCount))
            for i in stride(from: 0, to: Int(packetCount), by: step) {
                try enqueue(offset: i * packetBytes, bytes: min(step, Int(packetCount) - i) * packetBytes)
            }
        }
    }
}

/// Network bytes are read only when the decoder needs input; PCM is pulled at speaker speed.
@MainActor
final class EchoMuseMediaStreamReader {
    private let stream: EchoMuseHTTPStream
    private let decoder: EchoMuseAudioStreamDecoder
    private var ended = false

    init(url: URL) throws {
        decoder = try EchoMuseAudioStreamDecoder()
        stream = try EchoMuseHTTPStream(url: url)
    }

    deinit { stream.cancel() }

    func cancel() { stream.cancel() }

    func next() async throws -> Data? {
        while true {
            try Task.checkCancellation()
            if let pcm = try decoder.nextPCM() { return pcm }
            if ended { return nil }
            if let data = try await stream.next() { try decoder.append(data) }
            else { ended = true; try decoder.finish() }
        }
    }
}
