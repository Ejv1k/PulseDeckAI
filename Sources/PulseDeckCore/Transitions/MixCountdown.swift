import Foundation

/// Bars left before the outgoing track reaches its mix-out cue.
public enum MixCountdown {
    /// Whole 4/4 bars until `mixOut`, rounded up; nil without a tempo or once the point has passed.
    public static func barsRemaining(playhead: Double, mixOut: Double, bpm: Double) -> Int? {
        guard bpm.isFinite, bpm > 0, playhead.isFinite, mixOut.isFinite, playhead < mixOut else { return nil }
        return Int(((mixOut - playhead) / (240.0 / bpm)).rounded(.up))
    }
}

extension TrackCacheEntry {
    /// Where a mix of `bars` bars starts by itself: the mix-out cue, or as many whole phrases earlier as it takes
    /// to finish before the song does. A cue the DJ set by hand stays where it is. Nil when the mix can't fit.
    /// `timed`: the mix lasts a fixed time (Filter Echo) instead of following the bar lines.
    public func mixStart(bars: Int, timed: Bool = false) -> Double? {
        let phrase = 8, cue = cueMarkers.mixOutCue
        let lines = beatGrid.barTimestamps
        func fits(_ index: Int) -> Bool {
            let end = timed ? lines[index] + Double(bars) * beatsPerBar * 60 / bpm
                : index + bars < lines.count ? lines[index + bars]
                : lines[index] + Double(bars * 4) * beatGrid.beatIntervalSeconds
            return end <= cueMarkers.endTrimCue
        }
        guard bpm.isFinite, bpm > 0, bars > 0, var index = lines.firstIndex(where: { $0 >= cue - 0.02 }) else { return cue }
        if manualOverrides.overriddenFields.contains("cueMarkers") { return fits(index) ? cue : nil }
        while !fits(index) {
            index -= phrase
            guard index >= 0, lines[index] >= cueMarkers.startTrimCue else { return nil }
        }
        return lines[index]
    }
}
