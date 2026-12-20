import Foundation

/// The entity key must remain stable so HA retains the player and its area assignment.
enum ESPHomeMediaPlayer {
    static let key: UInt32 = 0x574D504C

    enum State: UInt64 { case idle = 1, playing = 2 }

    struct Status: Equatable {
        var state: State = .idle
        var volume: Float = 0.5
        var muted = false

        var payload: ESPHomeProtobuf {
            var p = ESPHomeProtobuf()
            p.fixed32(1, key)
            p.number(2, state.rawValue)
            p.fixed32(3, volume.bitPattern)
            p.number(4, muted ? 1 : 0)
            return p
        }
    }

    struct Command {
        let operation: UInt64?
        let volume: Float?
        let url: URL?
        let announcement: Bool

        init(_ p: ESPHomeProtobuf) throws {
            guard p.uint32(1) == key else { throw EchoMuseFailure("Unknown media player.") }
            operation = p.number(2) != 0 ? p.number(3) : nil
            if p.number(4) != 0 {
                // Proto3 omits a zero float even when has_volume is true.
                let value = Float(bitPattern: p.uint32(5) ?? 0)
                guard value.isFinite, (0...1).contains(value) else { throw EchoMuseFailure("Invalid media volume.") }
                volume = value
            } else { volume = nil }
            if p.number(6) != 0 {
                guard let data = p.bytes(7), let text = String(data: data, encoding: .utf8),
                      let value = URL(string: text), ["http", "https"].contains(value.scheme?.lowercased() ?? ""),
                      value.host != nil, value.user == nil, value.password == nil else {
                    throw EchoMuseFailure("Media requires an HTTP or HTTPS URL without embedded credentials.")
                }
                url = value
            } else { url = nil }
            announcement = p.number(8) != 0 && p.number(9) != 0
        }
    }

    static func info() -> ESPHomeProtobuf {
        var p = ESPHomeProtobuf()
        p.string(1, "speaker")
        p.fixed32(2, key)
        p.string(3, "Speaker")
        p.string(5, "mdi:speaker")
        // PLAY_MEDIA | VOLUME_SET | VOLUME_MUTE | VOLUME_STEP | STOP | BROWSE_MEDIA.
        // No pause/resume, queue or seek is advertised in the first version.
        p.number(11, (1 << 9) | (1 << 2) | (1 << 3) | (1 << 10) | (1 << 12) | (1 << 17))
        // HA's ffmpeg proxy converts radio, HLS and other source codecs progressively.
        var format = ESPHomeProtobuf()
        format.string(1, "wav")
        format.number(2, 48000)
        format.number(3, 1)
        format.number(5, 2)
        p.bytes(9, format.encoded)
        return p
    }
}
