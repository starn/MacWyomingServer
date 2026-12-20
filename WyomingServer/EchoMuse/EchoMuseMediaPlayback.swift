import Foundation
import WyomingKit

/// Progressive HTTP audio uses the same bounded PCM sender as Assist.
@MainActor
final class EchoMuseMediaPlayback {
    private var task: Task<Void, Never>?
    private var pendingURL: URL?
    private var generation: UInt64 = 0
    private(set) var status = ESPHomeMediaPlayer.Status()
    private var volumeBeforeMute: Float = 0.5
    private let playback: EchoMusePlayback
    private let setVolume: (Int) -> Void
    private let changed: (ESPHomeMediaPlayer.Status) -> Void
    private let log: (LogEntry.Level, String) -> Void
    var active: Bool { task != nil }

    init(playback: EchoMusePlayback, setVolume: @escaping (Int) -> Void,
         changed: @escaping (ESPHomeMediaPlayer.Status) -> Void,
         log: @escaping (LogEntry.Level, String) -> Void) {
        self.playback = playback
        self.setVolume = setVolume
        self.changed = changed
        self.log = log
    }

    func receivedVolume(_ level: Int) {
        let value = Float(level) / 127
        if status.muted && level != 0 { status.muted = false }
        if !status.muted { status.volume = value; volumeBeforeMute = value }
        changed(status)
    }

    func command(_ command: ESPHomeMediaPlayer.Command, canPlay: Bool) {
        if let volume = command.volume {
            status.volume = volume
            volumeBeforeMute = volume
            status.muted = false
            setVolume(Int((volume * 127).rounded()))
            changed(status)
        }
        if let operation = command.operation {
            switch operation {
            case 2, 13: stop() // STOP, TURN_OFF
            case 3:
                volumeBeforeMute = status.volume
                status.muted = true
                setVolume(0)
                changed(status)
            case 4:
                status.muted = false
                status.volume = volumeBeforeMute
                setVolume(Int((status.volume * 127).rounded()))
                changed(status)
            case 6, 7:
                let delta: Float = operation == 6 ? 0.05 : -0.05
                status.volume = min(1, max(0, status.volume + delta))
                volumeBeforeMute = status.volume
                status.muted = false
                setVolume(Int((status.volume * 127).rounded()))
                changed(status)
            default:
                log(.warning, "Media command is not supported (pause/resume and queues are not implemented)")
                return
            }
        }
        guard let url = command.url else { return }
        guard canPlay else {
            pendingURL = url
            log(.info, "Media playback queued until the voice response or alarm ends")
            return
        }
        pendingURL = nil
        play(url)
    }

    func stop() {
        pendingURL = nil
        task?.cancel()
    }

    func resumePending() {
        guard let url = pendingURL else { return }
        pendingURL = nil
        play(url)
    }

    func waitUntilStopped() async { await task?.value }

    private func play(_ url: URL) {
        let previous = task
        previous?.cancel()
        generation &+= 1
        let token = generation
        task = Task { [weak self] in
            guard let self else { return }
            // Wait for the old PCM tail before opening another stream on the same socket.
            await previous?.value
            defer {
                if self.generation == token {
                    self.task = nil
                    self.status.state = .idle
                    self.changed(self.status)
                }
            }
            do {
                try Task.checkCancellation()
                // A cancelled voice reply can still be draining already queued PCM.
                while self.playback.busy { try await Task.sleep(for: .milliseconds(20)) }
                let reader = try EchoMuseMediaStreamReader(url: url)
                defer { reader.cancel() }
                let chunks = AsyncThrowingStream<Data, Error>(unfolding: { try await reader.next() })
                let played = try await self.playback.play(chunks) {
                    self.status.state = .playing
                    self.changed(self.status)
                }
                if !played { self.log(.warning, "Media playback unavailable or empty") }
            } catch {
                // URLs can contain access tokens. Never include them or framework errors in logs.
                if !Task.isCancelled { self.log(.warning, "Media streaming failed (HTTP connection or unsupported audio; use Home Assistant transcoding for playlists/HLS)") }
            }
        }
    }
}
