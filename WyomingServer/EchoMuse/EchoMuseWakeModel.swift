import CryptoKit
import Foundation

struct EchoMuseWakeModel: Codable {
    let name: String
    let fileName: String

    static let maxBytes = 20 * 1024 * 1024

    nonisolated static func read(_ url: URL) throws -> Data {
        guard url.pathExtension.lowercased() == "onnx" else {
            throw EchoMuseFailure("Choose an OpenWakeWord .onnx classifier.")
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard !data.isEmpty, data.count <= maxBytes else {
            throw EchoMuseFailure("Choose a nonempty .onnx classifier up to 20 MB.")
        }
        return data
    }
}

/// A single programmatic EchoMuse shell session, used only to install a classifier.
@MainActor
final class EchoMuseWakeUpload {
    private enum Event {
        case connected(EchoMuseSocket)
        case line(String)
        case controlReady
    }

    let control: EchoMuseSocket
    private(set) var socket: EchoMuseSocket?
    private let events: AsyncThrowingStream<Event, Error>
    private let input: AsyncThrowingStream<Event, Error>.Continuation
    private var buffer = Data()

    init(control: EchoMuseSocket) {
        self.control = control
        (events, input) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(16))
    }

    func attach(_ socket: EchoMuseSocket) {
        self.socket = socket
        input.yield(.connected(socket))
    }

    func receive(_ data: Data) {
        guard buffer.count + data.count <= 4096 else {
            fail("Unexpected output from the Echo Dot.")
            return
        }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<end], as: UTF8.self)
            buffer.removeSubrange(...end)
            if case .dropped = input.yield(.line(line)) {
                fail("Unexpected output from the Echo Dot.")
                return
            }
        }
    }

    func fail(_ message: String) {
        input.finish(throwing: EchoMuseFailure(message))
        socket?.close()
    }

    func install(_ data: Data, fileName: String,
                 activate: (String, String) throws -> Void) async throws -> EchoMuseWakeModel {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let name = "wyoming-\(digest.prefix(32)).onnx"
        let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var events = events.makeAsyncIterator()
        guard case .connected(let socket) = try await events.next() else {
            throw EchoMuseFailure("The Echo Dot did not open its model transfer connection.")
        }
        try await socket.sendBinary(Data(Self.prepare.utf8))
        guard case .line(let line) = try await events.next(), line.hasPrefix("previous "),
              !line.dropFirst(9).isEmpty, line.utf8.count <= 521 else {
            throw EchoMuseFailure("The Echo Dot could not report its current model or find the local wake word files.")
        }
        let previous = String(line.dropFirst(9))
        try await socket.sendBinary(Data("decode > .wyoming-wake.part <<'__WYOMING_ONNX__'\n".utf8))
        // 3,072 bytes encode to exactly 4,096 characters, with padding only in the last line.
        for offset in stride(from: 0, to: data.count, by: 3072) {
            try Task.checkCancellation()
            let encoded = data[offset..<min(offset + 3072, data.count)].base64EncodedString()
            try await socket.sendBinary(Data((encoded + "\n").utf8))
        }
        let verify = """
        __WYOMING_ONNX__
        set -- $(checksum .wyoming-wake.part)
        if [ "$1" = '\(md5)' ] && chmod 644 .wyoming-wake.part && mv -f .wyoming-wake.part '\(name)'; then
            echo installed
        else
            echo transfer_failed
            exit 1
        fi
        """
        try await socket.sendBinary(Data((verify + "\n").utf8))
        guard case .line("installed") = try await events.next() else {
            throw EchoMuseFailure("The Echo Dot could not verify or install the uploaded file.")
        }
        try Task.checkCancellation()
        try activate(name, previous)
        let confirm = """
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
            if [ "$(current_model)" = '\(name)' ]; then echo applied; break; fi
            if [ "$attempt" = 10 ]; then echo apply_failed; break; fi
            sleep 1
        done
        """
        try await socket.sendBinary(Data((confirm + "\n").utf8))
        guard case .line("applied") = try await events.next() else {
            throw EchoMuseFailure("The Dot did not confirm the new wake word configuration.")
        }
        // A pong on /control follows any listen_state emitted while applying the config.
        let probe = Data(UUID().uuidString.utf8)
        control.onPong = { [weak self] payload in
            if payload == probe { self?.input.yield(.controlReady) }
        }
        defer { control.onPong = nil }
        control.ping(probe)
        guard case .controlReady = try await events.next() else {
            throw EchoMuseFailure("The Echo Dot disconnected while loading the model.")
        }
        return EchoMuseWakeModel(name: name, fileName: fileName)
    }

    private static let prepare = #"""
    current_model() {
        tr ',' '\n' < /tmp/em-config.json | sed -n 's/.*"owwModel":"\([^"]*\)".*/\1/p' | head -n 1
    }
    decode() { base64 -d 2>/dev/null || return 1; }
    checksum() { md5sum "$@" 2>/dev/null; }
    if command -v busybox >/dev/null 2>&1; then
        decode() { busybox base64 -d 2>/dev/null; }
        checksum() { busybox md5sum "$@" 2>/dev/null; }
    fi
    if cd /data/local/share/echomuse/oww &&
       [ -r libonnxruntime.so ] && [ -r melspectrogram.onnx ] && [ -r embedding_model.onnx ] &&
       [ "$(printf dGVzdA== | decode)" = test ] && [ -n "$(checksum /dev/null)" ]; then
        trap 'rm -f .wyoming-wake.part' EXIT
        model=$(current_model)
        printf 'previous %s\n' "$model"
    else
        echo not_ready
        exit 1
    fi
    """# + "\n"
}
