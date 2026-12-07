import Foundation

/// A replay preserves the 16 kHz mono PCM format and sends the frames faster.
struct EchoMuseAssistReplay {
    static let bytesPerSecond = 32_000
    private static let retainedSilenceBytes = 320 * bytesPerSecond / 1000
    private static let speed = 4

    let chunks: [Data]
    let duration: Double
    let trimmedDuration: Double

    init(_ chunks: [Data], trailingSilenceBytes: Int) {
        let originalBytes = chunks.reduce(0) { $0 + $1.count }
        // Keep the final 320 ms and never remove any part of an unconfirmed turn.
        var remaining = max(0, min(trailingSilenceBytes, originalBytes) - Self.retainedSilenceBytes)
        remaining -= remaining % 2
        let removed = remaining
        var replay = chunks
        while remaining > 0, let last = replay.popLast() {
            if last.count > remaining {
                replay.append(Data(last.dropLast(remaining)))
                break
            }
            remaining -= last.count
        }
        self.chunks = replay
        duration = Double(originalBytes - removed) / Double(Self.bytesPerSecond)
        trimmedDuration = Double(removed) / Double(Self.bytesPerSecond)
    }

    static func delay(afterBytes bytes: Int) -> Duration {
        .seconds(Double(bytes) / Double(bytesPerSecond * speed))
    }
}
