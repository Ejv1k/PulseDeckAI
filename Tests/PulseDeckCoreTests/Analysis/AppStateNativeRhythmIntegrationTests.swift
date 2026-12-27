import AVFoundation
import Foundation
@testable import PulseDeckAI
@testable import PulseDeckCore
import XCTest

@MainActor
final class AppStateNativeRhythmIntegrationTests: XCTestCase {
    private func makeLibrary() throws -> (root: URL, crate: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PulseDeck_AppStateNativeTests_\(UUID().uuidString)")
        let crate = root.appendingPathComponent("01_House")
        try FileManager.default.createDirectory(at: crate, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return (root, crate)
    }

    private func createSyntheticClickWAV(url: URL, durationSeconds: Double, sampleRate: Double = 22050.0, bpm: Double = 120.0) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let totalFrames = AVAudioFrameCount(round(durationSeconds * sampleRate))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            throw MelSpectrogramError.bufferAllocationFailed
        }
        buffer.frameLength = totalFrames
        let channelData = buffer.floatChannelData![0]
        let beatIntervalFrames = Int(sampleRate * (60.0 / bpm))

        for f in 0..<Int(totalFrames) {
            let beatIndex = f % beatIntervalFrames
            if beatIndex < 200 {
                let t = Double(beatIndex) / sampleRate
                let freq = (f % (4 * beatIntervalFrames) < 200) ? 880.0 : 440.0
                channelData[f] = Float(sin(2.0 * Double.pi * freq * t) * (1.0 - Double(beatIndex) / 200.0) * 0.8)
            } else {
                channelData[f] = 0.0
            }
        }
        try file.write(from: buffer)
    }

    private func createSilenceWAV(url: URL, durationSeconds: Double, sampleRate: Double = 22050.0) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let totalFrames = AVAudioFrameCount(round(durationSeconds * sampleRate))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            throw MelSpectrogramError.bufferAllocationFailed
        }
        buffer.frameLength = totalFrames
        let channelData = buffer.floatChannelData![0]
        for f in 0..<Int(totalFrames) {
            channelData[f] = 0.0
        }
        try file.write(from: buffer)
    }

    // MARK: - 1. Selected Method Dispatch & Header Independence

    func testSelectedMethodDispatchAndHeaderIndependence() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        // Default method is the native model
        XCTAssertEqual(app.selectedAnalysisMethod, .nativeModel)

        // Switching header method does NOT alter any track provenance
        app.selectedAnalysisMethod = .nativeModel
        XCTAssertEqual(app.selectedAnalysisMethod, .nativeModel)

        let trackURL = fixture.crate.appendingPathComponent("track1.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 6.0, bpm: 120.0)

        // Dispatch without explicit method parameter adopts selectedAnalysisMethod (.nativeModel)
        let task = app.analyzeTrack(relativePath: "01_House/track1.wav")
        XCTAssertEqual(app.activeAnalysisMethod["01_House/track1.wav"], .nativeModel)
        _ = await task.value

        let analyzed = app.loadedCache?.tracks["01_House/track1.wav"]
        XCTAssertEqual(analyzed?.analyzerVersion, "model-beatthis-small0-fixed1500-fp32-phrase1-key1-grid3-sing1-mix2")

        // Changing header selection back to .dsp does NOT relabel or mutate existing track entry
        app.selectedAnalysisMethod = .dsp
        let unmodifiedEntry = app.loadedCache?.tracks["01_House/track1.wav"]
        XCTAssertEqual(unmodifiedEntry?.analyzerVersion, "model-beatthis-small0-fixed1500-fp32-phrase1-key1-grid3-sing1-mix2")
    }

    // MARK: - 2. Same Source DSP -> Native -> DSP Cache Identity

    func testSameSourceDSPNativeDSPCacheIdentity() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        let trackURL = fixture.crate.appendingPathComponent("cycle.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 6.0, bpm: 120.0)
        let relPath = "01_House/cycle.wav"

        // 1. Analyze with DSP
        let dspTask1 = app.analyzeTrack(relativePath: relPath, method: .dsp)
        _ = await dspTask1.value
        let dsp1 = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(dsp1.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertEqual(dsp1.bpm, 120.0, accuracy: 2.0)

        // 2. Switch to Native CoreML
        let modelTask = app.analyzeTrack(relativePath: relPath, method: .nativeModel)
        _ = await modelTask.value
        let modelEntry = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(modelEntry.analyzerVersion, "model-beatthis-small0-fixed1500-fp32-phrase1-key1-grid3-sing1-mix2")
        XCTAssertEqual(modelEntry.bpm, 120.0, accuracy: 2.0)
        XCTAssertFalse(modelEntry.beatGrid.beatTimestamps.isEmpty)

        // 3. Switch back to DSP
        let dspTask2 = app.analyzeTrack(relativePath: relPath, method: .dsp)
        _ = await dspTask2.value
        let dsp2 = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(dsp2.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
    }

    // MARK: - 3. Stale Completion Cancellation Across Method Switch

    func testStaleCompletionCancellationAcrossMethodSwitch() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        let trackURL = fixture.crate.appendingPathComponent("race.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 6.0, bpm: 120.0)
        let relPath = "01_House/race.wav"

        // Fire first analysis (Model)
        let task1 = app.analyzeTrack(relativePath: relPath, method: .nativeModel)

        // Immediately trigger second analysis (DSP) for same track
        let task2 = app.analyzeTrack(relativePath: relPath, method: .dsp)

        _ = await task1.value
        _ = await task2.value

        // Final result must be the second request (DSP), not clobbered by stale task1
        let finalEntry = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(finalEntry.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertEqual(app.activeAnalysisMethod[relPath], .dsp)
    }

    // MARK: - 4. Shared Manual-Cue Save Preservation Across Native Analysis

    func testSharedManualCueSavePreservationAcrossNativeAnalysis() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        let trackURL = fixture.crate.appendingPathComponent("cues.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 8.0, bpm: 120.0)
        let relPath = "01_House/cues.wav"

        // Baseline analysis with DSP
        let dspTask = app.analyzeTrack(relativePath: relPath, method: .dsp)
        _ = await dspTask.value

        // Manually adjust cue markers on the track via persistence
        var entry = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        entry.cueMarkers = CueMarkers(startTrimCue: 1.25, vocalEntryCue: 2.50, mixOutCue: 6.75, endTrimCue: 7.80)
        entry.manualOverrides = ManualOverrides(
            isManual: true,
            overriddenFields: ["cueMarkers"],
            updatedAt: "2026-11-02T14:00:00Z"
        )
        try await editor.persistAnalyzedTrack(entry, libraryRootURL: fixture.root)

        // Re-analyze track with Native Model
        let modelTask = app.analyzeTrack(relativePath: relPath, method: .nativeModel)
        _ = await modelTask.value

        // Verified preserved manual cues
        let updated = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(updated.analyzerVersion, "model-beatthis-small0-fixed1500-fp32-phrase1-key1-grid3-sing1-mix2")
        XCTAssertEqual(updated.cueMarkers.startTrimCue, 1.25)
        XCTAssertEqual(updated.cueMarkers.vocalEntryCue, 2.50)
        XCTAssertEqual(updated.cueMarkers.mixOutCue, 6.75)
        XCTAssertEqual(updated.cueMarkers.endTrimCue, 7.80)
        XCTAssertTrue(updated.manualOverrides.isManual)
        XCTAssertTrue(updated.manualOverrides.overriddenFields.contains("cueMarkers"))
    }

    // MARK: - 5. Native Model Insufficient Beats Preserves Existing Valid Cache

    func testNativeModelInsufficientBeatsPreservesExistingValidCache() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        let trackURL = fixture.crate.appendingPathComponent("silence_test.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 6.0, bpm: 120.0)
        let relPath = "01_House/silence_test.wav"

        // 1. Establish valid baseline analysis with DSP
        let dspTask = app.analyzeTrack(relativePath: relPath, method: .dsp)
        _ = await dspTask.value
        let initialEntry = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(initialEntry.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertEqual(initialEntry.bpm, 120.0, accuracy: 2.0)

        // 2. Overwrite audio file with silent audio (yielding insufficient rhythm)
        try createSilenceWAV(url: trackURL, durationSeconds: 4.0)

        // 3. Re-analyze with Native Model
        let failTask = app.analyzeTrack(relativePath: relPath, method: .nativeModel)
        _ = await failTask.value

        // Status must record failure
        if case .failed = app.analysisStatus(for: relPath) {
            // Expected
        } else {
            XCTFail("Status must be .failed on insufficient rhythm audio")
        }

        // Cache entry MUST be preserved completely intact, not erased or corrupted
        let preservedEntry = try XCTUnwrap(app.loadedCache?.tracks[relPath])
        XCTAssertEqual(preservedEntry.analyzerVersion, LocalTrackAnalyzer.analyzerVersion, "Cache must retain previous valid analysis on failure")
        XCTAssertEqual(preservedEntry.bpm, initialEntry.bpm)
    }

    // MARK: - 6. Root Change Drops Stale In-Flight Analysis

    func testRootChangeDropsStaleInFlightAnalysis() async throws {
        let fixture1 = try makeLibrary()
        let fixture2 = try makeLibrary()

        let editor1 = WaveformEditorModel(libraryRootURL: fixture1.root)
        let app = AppState(libraryRootURL: fixture1.root, waveformEditorModel: editor1)

        let trackURL = fixture1.crate.appendingPathComponent("switch.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 6.0, bpm: 120.0)
        let relPath = "01_House/switch.wav"

        let task = app.analyzeTrack(relativePath: relPath, method: .nativeModel)

        // Change library root immediately while task is running
        app.libraryRootURL = fixture2.root

        _ = await task.value

        // The second library cache must not be contaminated by fixture1 analysis
        XCTAssertNil(app.loadedCache?.tracks[relPath])
    }

    // MARK: - 7. Cross-Track Busy Ownership

    func testHeldCrossTrackMethodRequestOwnsBusyStateAfterOlderCompletion() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        let trackA = fixture.crate.appendingPathComponent("trackA.wav")
        let trackB = fixture.crate.appendingPathComponent("trackB.wav")
        try createSyntheticClickWAV(url: trackA, durationSeconds: 6.0, bpm: 120.0)
        try createSyntheticClickWAV(url: trackB, durationSeconds: 6.0, bpm: 120.0)

        let relA = "01_House/trackA.wav"
        let relB = "01_House/trackB.wav"

        // Start track A (Native Model)
        let taskA = app.analyzeTrack(relativePath: relA, method: .nativeModel)

        // Immediately start track B (DSP)
        let taskB = app.analyzeTrack(relativePath: relB, method: .dsp)

        // Wait for task A to complete or cancel
        _ = await taskA.value

        // Busy state must remain true because track B is still active / winning
        // Older track A's defer must not clear the global busy flag of newer track B!
        XCTAssertEqual(app.activeAnalysisMethod[relB], .dsp)

        _ = await taskB.value

        XCTAssertFalse(app.isAnalyzingLibraryTrack)
        XCTAssertEqual(app.loadedCache?.tracks[relB]?.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
    }

    func testSupersededTrackIsMarkedCancelledAndCanBeRequestedAgain() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent("trackA.wav"), durationSeconds: 6.0, bpm: 120.0)
        try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent("trackB.wav"), durationSeconds: 6.0, bpm: 120.0)
        let relA = "01_House/trackA.wav"
        let relB = "01_House/trackB.wav"

        let taskA1 = app.analyzeTrack(relativePath: relA, method: .nativeModel)
        let taskB = app.analyzeTrack(relativePath: relB, method: .dsp)
        // A was superseded: it must not stay "running" forever.
        XCTAssertEqual(app.analysisStatus(for: relA), .failed("Analysis cancelled."))

        // Re-requesting A must start A, not hand back B's in-flight task.
        let taskA2 = app.analyzeTrack(relativePath: relA, method: .nativeModel)
        XCTAssertNotEqual(taskA2, taskB)
        XCTAssertEqual(app.analysisStatus(for: relA), .running)

        _ = await taskA1.value
        _ = await taskB.value
        _ = await taskA2.value
        XCTAssertEqual(app.analysisStatus(for: relA), .complete)
        XCTAssertFalse(app.isAnalyzingLibraryTrack)
    }

    // MARK: - 8. Manual Cue Merge Across Analysis Baseline

    func testManualCueSaveWhileAnalysisHeldOnDiskMergesAndRemainsLatest() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)

        let trackURL = fixture.crate.appendingPathComponent("trackM.wav")
        try createSyntheticClickWAV(url: trackURL, durationSeconds: 10.0, bpm: 120.0)
        let relPath = "01_House/trackM.wav"

        // 1. Seed baseline analysis
        _ = await app.analyzeTrack(relativePath: relPath, method: .dsp).value
        _ = await app.selectTrack(relativePath: relPath).value

        // 2. Perform Native Model analysis
        let modelTask = app.analyzeTrack(relativePath: relPath, method: .nativeModel)

        // 3. User makes manual edits in editor
        editor.setCue(.mixOut, toTime: 7.25)
        editor.toggleAITrimBypass()

        // 4. Await both analysis and editor saves
        _ = await modelTask.value
        await editor.waitForPendingSaves()

        // 5. Inspect saved disk entry
        let cacheURL = fixture.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName)
        let saved = try XCTUnwrap(CachePersistence.load(from: cacheURL)?.tracks[relPath])

        XCTAssertEqual(saved.analyzerVersion, NativeRhythmTrackAnalyzer.analyzerVersion)
        XCTAssertEqual(saved.cueMarkers.mixOutCue, 7.25, accuracy: 0.001)
        XCTAssertTrue(saved.aiTrimBypass)
        XCTAssertTrue(saved.manualOverrides.overriddenFields.contains("cueMarkers"))
        XCTAssertTrue(saved.manualOverrides.overriddenFields.contains("aiTrimBypass"))
        XCTAssertEqual(app.loadedCache?.tracks[relPath], saved)
        XCTAssertEqual(editor.cues.mixOutCue, 7.25, accuracy: 0.001)
    }
}

extension AppStateNativeRhythmIntegrationTests {
    func testManualBPMHalvingPersistsAndSurvivesReanalysis() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)
        try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent("trackT.wav"), durationSeconds: 10.0, bpm: 120.0)
        let relPath = "01_House/trackT.wav"

        _ = await app.analyzeTrack(relativePath: relPath, method: .dsp).value
        _ = await app.selectTrack(relativePath: relPath).value
        let analyzedBPM = try XCTUnwrap(editor.currentTrack?.bpm)
        XCTAssertGreaterThan(analyzedBPM, 0)

        editor.scaleBPM(by: 0.5)
        await editor.waitForPendingSaves()

        let cacheURL = fixture.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName)
        let saved = try XCTUnwrap(CachePersistence.load(from: cacheURL)?.tracks[relPath])
        XCTAssertEqual(saved.bpm, analyzedBPM * 0.5, accuracy: 1e-9)
        XCTAssertTrue(saved.manualOverrides.overriddenFields.contains("bpm"))

        // Re-analysis must keep the DJ's tempo.
        _ = await app.analyzeTrack(relativePath: relPath, method: .dsp).value
        let reanalyzed = try XCTUnwrap(CachePersistence.load(from: cacheURL)?.tracks[relPath])
        XCTAssertEqual(reanalyzed.bpm, saved.bpm, accuracy: 0.001)
    }
}

extension AppStateNativeRhythmIntegrationTests {
    func testAnalyzeCrateAnalyzesOnlyMissingTracksInOrder() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)
        app.selectedAnalysisMethod = .dsp
        for name in ["a.wav", "b.wav", "c.wav"] {
            try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent(name), durationSeconds: 6.0, bpm: 120.0)
        }
        _ = await app.analyzeTrack(relativePath: "01_House/a.wav", method: .dsp).value
        let before = try XCTUnwrap(app.loadedCache?.tracks["01_House/a.wav"]?.analysisTimestamp)

        let crate = LibraryCrateInfo(id: "01_House", folderName: "01_House", displayName: "[01] House",
                                     relativePath: "01_House", trackCount: 3, hasGitKeep: false,
                                     audioFiles: ["a.wav", "b.wav", "c.wav"])
        app.analyzeCrate(crate)
        XCTAssertEqual(app.crateAnalysisProgress?.total, 2, "Only b and c need analysis")
        await app.crateAnalysisTask?.value

        XCTAssertNil(app.crateAnalysisProgress)
        XCTAssertNotNil(app.loadedCache?.tracks["01_House/b.wav"])
        XCTAssertNotNil(app.loadedCache?.tracks["01_House/c.wav"])
        XCTAssertEqual(app.loadedCache?.tracks["01_House/a.wav"]?.analysisTimestamp, before)

        // The same name now holds different audio: decks reject the old analysis, so the crate needs it again.
        try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent("b.wav"), durationSeconds: 8.0, bpm: 100.0)
        app.analyzeCrate(crate)
        XCTAssertEqual(app.crateAnalysisProgress?.total, 1)
        await app.crateAnalysisTask?.value
        XCTAssertEqual(try XCTUnwrap(app.loadedCache?.tracks["01_House/b.wav"]).duration, 8, accuracy: 0.01)
    }
}

extension AppStateNativeRhythmIntegrationTests {
    func testDSPAnalyzeAllRefreshesOlderDSPResultsButNeverDowngradesModelOnes() async throws {
        let fixture = try makeLibrary()
        for name in ["a.wav", "b.wav", "c.wav"] {
            try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent(name), durationSeconds: 6.0, bpm: 120.0)
        }
        func entry(_ name: String, version: String) throws -> TrackCacheEntry {
            let fresh = try LocalTrackAnalyzer().analyze(url: fixture.crate.appendingPathComponent(name), libraryRoot: fixture.root)
            let json = try XCTUnwrap(String(data: JSONEncoder().encode(fresh), encoding: .utf8))
                .replacingOccurrences(of: LocalTrackAnalyzer.analyzerVersion, with: version)
            return try JSONDecoder().decode(TrackCacheEntry.self, from: Data(json.utf8))
        }
        let cache = PulseDeckLibraryCache(tracks: [
            "01_House/a.wav": try entry("a.wav", version: "local-dsp-1"),              // pre-key DSP result
            "01_House/b.wav": try entry("b.wav", version: NativeRhythmTrackAnalyzer.analyzerVersion),
        ])
        try CachePersistence.saveAtomic(cache: cache, to: fixture.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: WaveformEditorModel(libraryRootURL: fixture.root),
                           loadedCache: cache)
        app.selectedAnalysisMethod = .dsp
        let crate = LibraryCrateInfo(id: "01_House", folderName: "01_House", displayName: "[01] House",
                                     relativePath: "01_House", trackCount: 3, hasGitKeep: false,
                                     audioFiles: ["a.wav", "b.wav", "c.wav"])
        app.analyzeCrate(crate)
        XCTAssertEqual(app.crateAnalysisProgress?.total, 2, "Outdated DSP a and missing c; model-analyzed b stays")
        await app.crateAnalysisTask?.value
        XCTAssertEqual(app.loadedCache?.tracks["01_House/a.wav"]?.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertEqual(app.loadedCache?.tracks["01_House/b.wav"]?.analyzerVersion, NativeRhythmTrackAnalyzer.analyzerVersion)
    }

    func testManualAnalyzeDuringCrateBatchStopsBatchAndKeepsUserRun() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)
        app.selectedAnalysisMethod = .dsp
        for name in ["a.wav", "b.wav", "c.wav", "x.wav"] {
            try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent(name), durationSeconds: 6.0, bpm: 120.0)
        }

        let crate = LibraryCrateInfo(id: "01_House", folderName: "01_House", displayName: "[01] House",
                                     relativePath: "01_House", trackCount: 3, hasGitKeep: false,
                                     audioFiles: ["a.wav", "b.wav", "c.wav"])
        app.analyzeCrate(crate)
        // Wait (bounded) until the batch is really analyzing its first track.
        for _ in 0..<2000 where app.analysisStatus(for: "01_House/a.wav") != .running {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(app.analysisStatus(for: "01_House/a.wav"), .running)
        let userTask = app.analyzeTrack(relativePath: "01_House/x.wav", method: .dsp)
        await app.crateAnalysisTask?.value
        await userTask.value

        XCTAssertEqual(app.analysisStatus(for: "01_House/x.wav"), .complete)
        XCTAssertNil(app.crateAnalysisProgress)
        XCTAssertNil(app.loadedCache?.tracks["01_House/c.wav"])
    }

    func testCancelCrateAnalysisResetsStateImmediately() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)
        app.selectedAnalysisMethod = .dsp
        for name in ["a.wav", "b.wav"] {
            try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent(name), durationSeconds: 6.0, bpm: 120.0)
        }

        let crate = LibraryCrateInfo(id: "01_House", folderName: "01_House", displayName: "[01] House",
                                     relativePath: "01_House", trackCount: 2, hasGitKeep: false,
                                     audioFiles: ["a.wav", "b.wav"])
        app.analyzeCrate(crate)
        app.cancelCrateAnalysis()
        XCTAssertNil(app.crateAnalysisProgress)
        XCTAssertNil(app.crateAnalysisTask)

        app.analyzeCrate(crate)
        XCTAssertNotNil(app.crateAnalysisProgress)
        await app.crateAnalysisTask?.value
    }

    func testLibraryRootChangeCancelsCrateBatch() async throws {
        let fixture1 = try makeLibrary()
        let fixture2 = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture1.root)
        let app = AppState(libraryRootURL: fixture1.root, waveformEditorModel: editor)
        app.selectedAnalysisMethod = .dsp
        for name in ["a.wav", "b.wav", "c.wav"] {
            try createSyntheticClickWAV(url: fixture1.crate.appendingPathComponent(name), durationSeconds: 6.0, bpm: 120.0)
        }

        let crate = LibraryCrateInfo(id: "01_House", folderName: "01_House", displayName: "[01] House",
                                     relativePath: "01_House", trackCount: 3, hasGitKeep: false,
                                     audioFiles: ["a.wav", "b.wav", "c.wav"])
        app.analyzeCrate(crate)
        app.libraryRootURL = fixture2.root
        XCTAssertNil(app.crateAnalysisProgress)
        XCTAssertNil(app.crateAnalysisTask)
    }

    func testHalveThenDoubleBPMRestoresExactValue() async throws {
        let fixture = try makeLibrary()
        let editor = WaveformEditorModel(libraryRootURL: fixture.root)
        let app = AppState(libraryRootURL: fixture.root, waveformEditorModel: editor)
        let relPath = "01_House/t.wav"
        try createSyntheticClickWAV(url: fixture.crate.appendingPathComponent("t.wav"), durationSeconds: 6.0, bpm: 120.0)

        await app.analyzeTrack(relativePath: relPath, method: .dsp).value
        await app.selectTrack(relativePath: relPath).value
        let original = try XCTUnwrap(editor.currentTrack?.bpm)
        editor.scaleBPM(by: 0.5)
        editor.scaleBPM(by: 2)
        await editor.waitForPendingSaves()
        XCTAssertEqual(editor.currentTrack?.bpm, original)
    }
}
