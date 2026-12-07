import Foundation

/// Adaptive three-band suppression for 16 kHz mono PCM. A fresh instance is
/// used per capture so one Dot's background does not affect a later turn.
final class PCMNoiseSuppressor {
    private struct Band {
        var minimum = Double.infinity
        var noisePower = 64.0
        var observationTime = 0.0
        var gain = 1.0

        mutating func update(power: Double, seconds: Double) -> Double {
            minimum = min(minimum, power)
            observationTime += seconds
            if observationTime >= 0.6 {
                // A quiet interval lowers the estimate quickly. A rise takes
                // several observations so speech does not immediately become noise.
                noisePower += (minimum - noisePower) * (minimum < noisePower ? 0.65 : 0.22)
                observationTime = 0
                minimum = .infinity
            }

            let ratio = power / max(1, noisePower)
            let weight = min(1, max(0, (ratio - 1.45) / 2.55))
            let target = 0.08 + 0.92 * weight
            let previousGain = gain
            gain += (target - gain) * (1 - exp(-seconds / (target > gain ? 0.025 : 0.10)))
            return previousGain
        }
    }

    private struct Sample {
        let low: Double
        let mid: Double
        let high: Double
    }

    private static let sampleRate = 16_000.0
    private static let lowCoefficient = 1 - exp(-2 * Double.pi * 220 / sampleRate)
    private static let midCoefficient = 1 - exp(-2 * Double.pi * 1_800 / sampleRate)
    private var lowPass = 0.0
    private var midPass = 0.0
    private var lowBand = Band()
    private var midBand = Band()
    private var highBand = Band()

    func process(_ pcm: Data) -> Data {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return pcm }
        let count = pcm.count / 2
        var samples: [Sample] = []
        samples.reserveCapacity(count)
        var lowPower = 0.0
        var midPower = 0.0
        var highPower = 0.0
        pcm.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let input = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                lowPass += Self.lowCoefficient * (input - lowPass)
                midPass += Self.midCoefficient * (input - midPass)
                let mid = midPass - lowPass
                let high = input - midPass
                samples.append(Sample(low: lowPass, mid: mid, high: high))
                lowPower += lowPass * lowPass
                midPower += mid * mid
                highPower += high * high
            }
        }

        let seconds = Double(count) / Self.sampleRate
        let oldLow = lowBand.update(power: lowPower / Double(count), seconds: seconds)
        let oldMid = midBand.update(power: midPower / Double(count), seconds: seconds)
        let oldHigh = highBand.update(power: highPower / Double(count), seconds: seconds)
        var output = Data(count: pcm.count)
        output.withUnsafeMutableBytes { bytes in
            for (index, sample) in samples.enumerated() {
                let position = Double(index + 1) / Double(count)
                let low = sample.low * (oldLow + (lowBand.gain - oldLow) * position)
                let mid = sample.mid * (oldMid + (midBand.gain - oldMid) * position)
                let high = sample.high * (oldHigh + (highBand.gain - oldHigh) * position)
                let filtered = Int16(clamping: Int((low + mid + high).rounded()))
                bytes.storeBytes(of: filtered.littleEndian, toByteOffset: index * 2, as: Int16.self)
            }
        }
        return output
    }
}
