import Foundation

/// The rhythm model marks where a beat is felt, which can sit up to 40 ms away from the drum hit and differs
/// from song to song. Two songs lined up on those marks flam, so the grid moves to where the hits are.
enum BeatOnsetAligner {
    /// Seconds to add to every beat of the track; 0 when the hits give no clear answer.
    static func offset(samples: [Float], sampleRate: Double, beats: [Double]) -> Double {
        guard sampleRate > 0, let last = beats.last else { return 0 }
        let hop = max(1, Int(sampleRate * 0.002))
        let step = Double(hop) / sampleRate
        let onsets = onsetCurve(samples, hop: hop, sampleRate: sampleRate)
        func strength(_ time: Double) -> Double {
            let index = Int((time / step).rounded())
            return onsets.indices.contains(index) ? onsets[index] : 0
        }
        let shifts = (-30...30).map { Double($0) * 0.002 }
        var found: [Double] = []
        for start in stride(from: beats[0], to: last - 8, by: 16) {
            guard let line = TransitionPlanner.localBeatLine(beats, from: start, through: start + 16) else { continue }
            let count = Int(min(16, last - start) / line.interval)
            let scores = shifts.map { shift -> Double in
                var sum = 0.0
                for beat in 0..<max(0, count) { sum += strength(line.phase + Double(beat) * line.interval + shift) }
                return sum
            }
            // A clear peak only: a flat curve means no drums to align to.
            guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }),
                  scores[best] > 2 * scores.reduce(0, +) / Double(scores.count) else { continue }
            found.append(shifts[best])
        }
        found.sort()
        // Most of the song must agree; a wandering answer would do more harm than the model's own mark.
        guard found.count >= 4, found[found.count * 3 / 4] - found[found.count / 4] <= 0.016 else { return 0 }
        return found[found.count / 2]
    }

    /// Rise of bass energy plus rise of overall energy, 10 ms after against 10 ms before, smoothed over 6 ms.
    private static func onsetCurve(_ samples: [Float], hop: Int, sampleRate: Double) -> [Double] {
        let count = samples.count / hop
        guard count > 12 else { return [] }
        var bass = [Double](repeating: 0, count: count), full = bass
        let alpha = 1 - exp(-2 * Double.pi * 150 / sampleRate)
        var low = 0.0, lower = 0.0
        for index in 0..<(count * hop) {
            let value = Double(samples[index])
            low += alpha * (value - low)
            lower += alpha * (low - lower)
            bass[index / hop] += lower * lower
            full[index / hop] += value * value
        }
        let floor = 1e-4 * Double(hop) // Silence must not count as a hit.
        func rise(_ energy: [Double], _ index: Int) -> Double {
            let after = energy[index..<(index + 5)].reduce(0, +), before = energy[(index - 5)..<index].reduce(0, +)
            return max(0, log((after + floor) / (before + floor)))
        }
        var raw = [Double](repeating: 0, count: count)
        for index in 5..<(count - 5) { raw[index] = rise(bass, index) + rise(full, index) }
        var curve = raw
        for index in 1..<(count - 1) { curve[index] = raw[index] + (raw[index - 1] + raw[index + 1]) / 2 }
        return curve
    }
}
