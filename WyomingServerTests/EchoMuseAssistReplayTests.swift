import Foundation
import Testing
@testable import WyomingServer

struct EchoMuseAssistReplayTests {
    @Test func retainsSpeechInteriorPausesAndAGuardAfterTheLastWord() {
        let speech = Data(repeating: 12, count: 16_000)
        let insidePause = Data(count: 3_200)
        let trailingSilence = Data(count: 38_400)
        // The last speech and the first part of the silence share a frame.
        let mixedFrame = speech + trailingSilence.prefix(12_000)
        let chunks = [speech, insidePause, mixedFrame, Data(trailingSilence.dropFirst(12_000))]
        let replay = EchoMuseAssistReplay(chunks, trailingSilenceBytes: trailingSilence.count)
        #expect(replay.chunks == [speech, insidePause, speech + Data(count: 10_240)])
        #expect(abs(replay.trimmedDuration - 0.88) < 0.0001)
    }

    @Test func preservesUnconfirmedAudioAndShortTails() {
        let chunks = [Data(repeating: 12, count: 3_200), Data(count: 3_200)]
        #expect(EchoMuseAssistReplay(chunks, trailingSilenceBytes: 0).chunks == chunks)
        #expect(EchoMuseAssistReplay(chunks, trailingSilenceBytes: 3_200).chunks == chunks)
        #expect(EchoMuseAssistReplay.delay(afterBytes: 32_000) == .milliseconds(250))
    }
}
