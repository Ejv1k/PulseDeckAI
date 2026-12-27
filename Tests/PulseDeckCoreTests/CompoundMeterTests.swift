import XCTest
@testable import PulseDeckCore

final class CompoundMeterTests: XCTestCase {
    /// Regular grid over 240 s with a downbeat every `beatsPerBar` beats.
    private func grid(bpm: Double, beatsPerBar: Int?) -> BeatGrid {
        let interval = 60 / bpm
        let beats = (0..<Int(239 / interval)).map { 0.5 + Double($0) * interval }
        let downbeats = beatsPerBar.map { step in stride(from: 0, to: beats.count, by: step).map { beats[$0] } }
        return BeatGrid(firstBeatOffsetSeconds: beats[0], beatIntervalSeconds: interval, beatTimestamps: beats, downbeatTimestamps: downbeats)
    }

    private func entry(_ path: String, bpm: Double, beatsPerBar: Int?) -> TrackCacheEntry {
        TrackCacheEntry(
            relativePath: path, fileFingerprint: "fp", fileSizeBytes: 100, fileModificationTime: "",
            duration: 240, sampleRate: 44100, channels: 2, bitDepth: 16, bpm: bpm, musicalKey: "8A", confidence: 0.9,
            waveformMetadata: WaveformMetadata(sampleCount: 1, downsampleFactor: 1, peakValues: [0], lowBandPeaks: [0], midBandPeaks: [0], highBandPeaks: [0]),
            beatGrid: grid(bpm: bpm, beatsPerBar: beatsPerBar),
            structure: TrackStructure(sections: [], vocalSegments: []),
            cueMarkers: CueMarkers(startTrimCue: 10, vocalEntryCue: 30, mixOutCue: 150, endTrimCue: 235),
            aiTrimBypass: false, manualOverrides: ManualOverrides(), analyzerVersion: "1.0", analysisTimestamp: ""
        )
    }

    func testSixBeatBarsReadAsCompoundAndShowFeltTempo() {
        let ballad = entry("perfect.mp3", bpm: 187.5, beatsPerBar: 6)
        XCTAssertTrue(ballad.beatGrid.isCompoundMeter)
        XCTAssertEqual(ballad.displayBPM, 62.5, accuracy: 1e-9)
        XCTAssertEqual(ballad.tempoLabel, "62.5 BPM · 6/8")
        XCTAssertEqual(ballad.beatsPerBar, 6)
        // Duplicated, unsorted downbeats still read as 6/8.
        let shuffled = BeatGrid(firstBeatOffsetSeconds: ballad.beatGrid.firstBeatOffsetSeconds, beatIntervalSeconds: ballad.beatGrid.beatIntervalSeconds,
                                beatTimestamps: ballad.beatGrid.beatTimestamps,
                                downbeatTimestamps: (ballad.beatGrid.downbeatTimestamps ?? []).reversed() + (ballad.beatGrid.downbeatTimestamps ?? []))
        XCTAssertTrue(shuffled.isCompoundMeter)
        // A 6/8 bar (6 eighths at 187.5) lasts 1.92 s: 19.2 s holds 10 bars.
        XCTAssertEqual(MixCountdown.barsRemaining(playhead: 0, mixOut: 19.2, bpm: ballad.bpm * 4 / ballad.beatsPerBar), 10)

        let pop = entry("pop.mp3", bpm: 125, beatsPerBar: 4)
        XCTAssertFalse(pop.beatGrid.isCompoundMeter)
        XCTAssertEqual(pop.tempoLabel, "125.0 BPM")
        XCTAssertFalse(entry("nodownbeats.mp3", bpm: 125, beatsPerBar: nil).beatGrid.isCompoundMeter)
    }

    func testLongMixesStartWholePhrasesBeforeTheCueSoTheyEndWithTheSong() {
        var track = entry("pop.mp3", bpm: 120, beatsPerBar: 4) // One bar lasts 2 s; the song ends at 235 s.
        let cue = track.beatGrid.barTimestamps.first { $0 >= 210 }!
        track.cueMarkers.mixOutCue = cue
        XCTAssertEqual(track.mixStart(bars: 8), cue)
        XCTAssertEqual(track.mixStart(bars: 16) ?? 0, cue - 16, accuracy: 0.001)
        XCTAssertEqual(track.mixStart(bars: 32) ?? 0, cue - 48, accuracy: 0.001)
        XCTAssertEqual(track.mixStart(bars: 16, timed: true) ?? 0, cue - 16, accuracy: 0.001)
        var waltz = entry("waltz.mp3", bpm: 120, beatsPerBar: 3) // Real bars last 1.5 s, so 32 of them take 48 s.
        waltz.cueMarkers.endTrimCue = 200
        XCTAssertEqual(waltz.mixStart(bars: 32), waltz.beatGrid.barTimestamps.first { $0 >= 150 })
        var byHand = track
        byHand.manualOverrides = ManualOverrides(overriddenFields: ["cueMarkers"])
        XCTAssertEqual(byHand.mixStart(bars: 8), cue)
        XCTAssertNil(byHand.mixStart(bars: 32), "The DJ's own cue never moves")
        track.cueMarkers.vocalEntryCue = 200
        track.cueMarkers.startTrimCue = 200
        XCTAssertNil(track.mixStart(bars: 32), "No room at all")
    }

    func testAMixSkipsALongNearlySilentOpening() throws {
        // Ten peaks per second; the song starts at 10 s.
        func song(quietFor quiet: Int, manual: Bool = false, sparse: Bool = false) -> TrackTransitionDescriptor {
            let base = entry("video.mp3", bpm: 120, beatsPerBar: 4)
            return TrackTransitionDescriptor(deck: .deckB, duration: 240, bpm: 120, confidence: 0.9, cueMarkers: base.cueMarkers, beatGrid: base.beatGrid,
                                             peaks: (0..<2400).map { sparse && $0 % 5 != 0 ? 0.01 : $0 < (10 + quiet) * 10 ? 0.15 : 1 }, hasManualCues: manual)
        }
        XCTAssertEqual(TransitionPlanner.audibleStart(song(quietFor: 20)), 30, accuracy: 2)
        XCTAssertEqual(TransitionPlanner.audibleStart(song(quietFor: 20, sparse: true)), 30, accuracy: 2, "Single hits with gaps between them")
        XCTAssertEqual(TransitionPlanner.audibleStart(song(quietFor: 4)), 10, "A short fade-in stays")
        XCTAssertEqual(TransitionPlanner.audibleStart(song(quietFor: 60)), 10, "Quiet on purpose")
        XCTAssertEqual(TransitionPlanner.audibleStart(song(quietFor: 20, manual: true)), 10, "The DJ's own cue never moves")

        let outgoing = TrackTransitionDescriptor(deck: .deckA, cacheEntry: entry("out.mp3", bpm: 120, beatsPerBar: 4))
        func seek(_ style: TransitionStyle) throws -> Double? {
            try TransitionPlanner().plan(TransitionRequest(outgoingTrack: outgoing, incomingTrack: song(quietFor: 20), style: style)).events
                .compactMap { if case .seek(_, let position) = $0.command { return position } else { return nil } }.first
        }
        XCTAssertEqual(try XCTUnwrap(seek(.filterEchoWash(durationSeconds: 15, echoSend: 0.5))), 24, accuracy: 2, "Full before the faders meet")
        XCTAssertEqual(try XCTUnwrap(seek(.hardCutOnDrop(bars: 8, allowFallbackToFilter: false))), 30, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(seek(.beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false))), 30, accuracy: 2)
    }

    func testMeterMismatchIsNotATempoMatchAndBlocksBassSwapOnly() throws {
        let ballad = entry("perfect.mp3", bpm: 187.5, beatsPerBar: 6)
        let fast44 = entry("fast.mp3", bpm: 187.5, beatsPerBar: 4)
        let fit = TrackCompatibility.evaluate(candidate: fast44, reference: ballad)
        XCTAssertEqual(fit.tempo, .meterMismatch)
        XCTAssertFalse(fit.tempo.isCompatible)
        XCTAssertEqual(TrackCompatibility.evaluate(candidate: ballad, reference: ballad).tempo, .compatible(deltaPercent: 0))

        let outgoing = TrackTransitionDescriptor(deck: .deckA, cacheEntry: ballad)
        let incoming = TrackTransitionDescriptor(deck: .deckB, cacheEntry: fast44)
        let planner = TransitionPlanner()
        XCTAssertThrowsError(try planner.plan(TransitionRequest(outgoingTrack: outgoing, incomingTrack: incoming, style: .beatSyncedBassSwap(bars: 8)))) {
            XCTAssertEqual($0 as? TransitionPlanningError, .meterMismatch)
        }
        XCTAssertTrue(try planner.plan(TransitionRequest(outgoingTrack: outgoing, incomingTrack: incoming,
                                                         style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: true))).metadata.isFallback)
        XCTAssertNoThrow(try planner.plan(TransitionRequest(outgoingTrack: outgoing, incomingTrack: incoming, style: .hardCutOnDrop())))
    }

    func testCompatibilityBadgesUsePlainWords() {
        let key = CamelotKey(number: 7, mode: .minor)!
        XCTAssertEqual(KeyCompatibility.harmonic(key: key, relationship: .exact).badgeLabel, "\(key.notation) same key")
        XCTAssertEqual(KeyCompatibility.harmonic(key: key, relationship: .relative).badgeLabel, "\(key.notation) relative key")
        XCTAssertEqual(KeyCompatibility.harmonic(key: key, relationship: .adjacentPlus).badgeLabel, "\(key.notation) next key")
        XCTAssertEqual(KeyCompatibility.clash(key: key).badgeLabel, "\(key.notation) key clash")
        XCTAssertEqual(KeyCompatibility.unknown.badgeLabel, "Key unknown")
        XCTAssertEqual(TempoCompatibility.mismatch(deltaPercent: 7.3).badgeLabel, "+7.3% tempo too far")
        XCTAssertEqual(TempoCompatibility.meterMismatch.badgeLabel, "6/8 vs 4/4")
        XCTAssertEqual(TrackAnalysisMethod.dsp.displayName, "Quick")
        XCTAssertEqual(TrackAnalysisMethod.nativeModel.displayName, "Accurate")
        XCTAssertEqual(TrackAnalysisMethod.nativeModel.rawValue, "Model", "Stored identifier must not change")
    }
}
