import XCTest
import AppKit
import SwiftUI
import AVFoundation
import CryptoKit
@testable import PulseDeckCore
@testable import PulseDeckAI

@MainActor
final class LibraryDeckWorkflowTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let root: URL
        let audio: AudioEngineCoordinator
        let app: AppState
        let path = "00_Private/fresh.wav"

        init(persistence: (any WaveformTrackPersisting)? = nil, duration: Double = 1, clicks: Bool = false) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryWorkflow-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("00_Private"), withIntermediateDirectories: true)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            do {
                let file = try AVAudioFile(forWriting: root.appendingPathComponent(path), settings: format.settings)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44100 * duration)))
                buffer.frameLength = buffer.frameCapacity
                let data = try XCTUnwrap(buffer.floatChannelData)
                for frame in 0..<Int(buffer.frameLength) {
                    let sample: Float = clicks ? (frame % 22050 < 353 ? 0.9 : 0) : Float(sin(Double(frame) * 0.06) * 0.2)
                    data[0][frame] = sample; data[1][frame] = sample
                }
                try file.write(from: buffer)
            }
            audio = AudioEngineCoordinator(hal: MockAudioHardware())
            try audio.masterAudioEngine.rawEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            try audio.cueAudioEngine.rawEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            try audio.start()
            let editor = WaveformEditorModel(libraryRootURL: root, persistence: persistence ?? WaveformPersistenceActor())
            app = AppState(libraryRootURL: root, waveformEditorModel: editor,
                           audioCoordinator: audio, startCoordinator: false)
            let scan = LibraryScanner().scan(libraryURL: root)
            app.scanSummary = scan
            app.selectedCrate = scan.crates.first
        }

        func cleanup() {
            app.stopPreview()
            audio.stop()
            try? FileManager.default.removeItem(at: root)
        }

        func peak() throws -> Float {
            let engine = audio.masterAudioEngine.rawEngine
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
            XCTAssertEqual(try engine.renderOffline(4096, to: buffer), .success)
            let samples = try XCTUnwrap(buffer.floatChannelData)
            return (0..<Int(buffer.frameLength)).reduce(0) { max($0, abs(samples[0][$1])) }
        }
    }

    private struct CaptureAction: PrimitiveButtonStyle {
        let capture: (@escaping @MainActor () -> Void) -> Void
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onAppear { capture { configuration.trigger() } }
        }
    }

    private func press<V: View>(_ button: V) throws {
        _ = NSApplication.shared
        let ready = expectation(description: "Real production button mounted")
        var action: (@MainActor () -> Void)?
        let host = NSHostingView(rootView: button.buttonStyle(CaptureAction {
            action = $0; ready.fulfill()
        }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        wait(for: [ready], timeout: 2)
        try XCTUnwrap(action)()
    }

    func testUnanalyzedLibrarySelectionAndActualLoadButtonDecodeIntoEmptyDeck() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try press(LibraryTrackSelectionButton(appState: f.app, relativePath: f.path) { Text("fresh.wav") }.button)
        XCTAssertEqual(f.app.selectedTrackPath, f.path)
        XCTAssertNil(f.app.loadedCache)
        try press(LibraryDeckLoadButton(appState: f.app, deck: .deckA, title: "DECK A", color: .blue).button)
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, f.root.appendingPathComponent(f.path))
        XCTAssertEqual(f.app.deckATrack?.relativePath, f.path)
        XCTAssertEqual(f.app.deckATrack?.duration ?? 0, 1, accuracy: 0.001)
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        XCTAssertGreaterThan(try f.peak(), 0.1, "The real graph must schedule audible offline PCM")
    }
    func testTypedDropProtectsOnAirDeckAndPreservesSelection() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.app.selectedTrackPath = "another-selection.wav"
        let original = LibraryTrackTransfer(libraryRoot: f.root, relativePath: f.path)
        let payload = try JSONDecoder().decode(LibraryTrackTransfer.self, from: JSONEncoder().encode(original))
        XCTAssertTrue(f.app.loadDroppedTracks([payload], deck: .deckA))
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(f.app.selectedTrackPath, "another-selection.wav")
        XCTAssertEqual(f.app.focusedMasterDeck, .deckA)
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, f.root.appendingPathComponent(f.path))
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        let generation = f.audio.deckAGraph.scheduleGeneration
        XCTAssertFalse(f.app.loadDroppedTracks([payload], deck: .deckA))
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertTrue(f.app.deckLoadMessage(for: .deckA)?.contains("Safety Lock") == true)
        XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
        XCTAssertGreaterThan(try f.peak(), 0.1)
        XCTAssertTrue(f.app.loadDroppedTracks([payload], deck: .deckB))
        await f.app.waitForPendingDeckLoad(deck: .deckB)
        XCTAssertTrue(f.audio.deckAGraph.isMasterPlaying)
    }

    func testInvalidStaleMultipleAndCorruptDropsLeaveGraphUnchangedWithFeedback() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let good = LibraryTrackTransfer(libraryRoot: f.root, relativePath: f.path)
        XCTAssertTrue(f.app.loadDroppedTracks([good], deck: .deckA))
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        let url = f.audio.deckAGraph.loadedTrackURL
        let generation = f.audio.deckAGraph.scheduleGeneration
        let outside = f.root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("not audio".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent("00_Private/link.wav"), withDestinationURL: outside)
        for path in ["../escape.wav", outside.path, "00_Private/missing.wav", "00_Private/link.wav", "00_Private/file.txt"] {
            f.app.loadDroppedTracks([LibraryTrackTransfer(libraryRoot: f.root, relativePath: path)], deck: .deckA)
            await f.app.waitForPendingDeckLoad(deck: .deckA)
            XCTAssertTrue(f.app.deckLoadMessage(for: .deckA)?.contains("Unable to load") == true, path)
        }
        try Data("not audio".utf8).write(to: f.root.appendingPathComponent("00_Private/corrupt.wav"))
        XCTAssertFalse(f.app.loadTrack(relativePath: "00_Private/corrupt.wav", deck: .deckA))
        XCTAssertTrue(f.app.deckLoadMessage(for: .deckA)?.contains("Unable to load") == true)
        XCTAssertFalse(f.app.loadDroppedTracks([good, good], deck: .deckA))
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertFalse(f.app.loadDroppedTracks([LibraryTrackTransfer(libraryRoot: outside.deletingLastPathComponent(), relativePath: f.path)], deck: .deckA))
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, url)
        XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
    }

    func testOnlyTracksHeardOnMasterCountAsPlayedTonight() throws {
        let f = try Fixture(duration: 3); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        XCTAssertTrue(f.app.playedTonight.isEmpty, "Loading alone is not playing")
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        XCTAssertEqual(f.app.playedTonight, [f.path])
    }

    func testSetListKeepsOrderAndCountsPauseAndResumeOnce() throws {
        let f = try Fixture(duration: 3); defer { f.cleanup() }
        XCTAssertTrue(f.app.playLog.isEmpty)
        f.app.setMasterSafetyLockEnabled(false)
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        for _ in 0..<3 { f.app.toggleDeckPlay(deck: .deckA) } // play, pause, resume
        XCTAssertEqual(f.app.playLog.map(\.path), [f.path])
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckB))
        f.app.toggleDeckPlay(deck: .deckB)
        XCTAssertEqual(f.app.playLog.map(\.path), [f.path, f.path], "The same song played again is a second line")
        XCTAssertTrue(f.app.stopDeck(deck: .deckA))
        f.app.startNewSet()
        XCTAssertTrue(f.app.playLog.isEmpty)
        for _ in 0..<2 { f.app.toggleDeckPlay(deck: .deckB) } // still the old set's song
        XCTAssertTrue(f.app.playLog.isEmpty)
        f.app.toggleDeckPlay(deck: .deckA)
        XCTAssertEqual(f.app.playLog.count, 1, "A rehearsed song that opens the new set counts")
    }

    func testSetListTextAndOldSavedSets() throws {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        let log = [PlayedTrack(path: "01_Pop/ABBA - Gimme! (Official Video).mp3", startedAt: start),
                   PlayedTrack(path: "01_Pop/Daft Punk - One More Time.mp3", startedAt: start.addingTimeInterval(240))]
        let text = SetList.text(log, locale: Locale(identifier: "en_GB"), timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertEqual(text, "Set list, 23 December 2026\n\n1.  04:26  ABBA - Gimme!\n2.  04:30  Daft Punk - One More Time\n")
        XCTAssertEqual(SetList.text([]), "")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try SetList.write(log, to: file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), SetList.text(log))
        let old = try JSONDecoder().decode(SavedSet.self, from: Data(#"{"upNext":["a"],"played":["b"]}"#.utf8))
        XCTAssertEqual(old.played, ["b"])
        XCTAssertNil(old.log)
        let saved = SavedSet(upNext: [], played: [], log: log)
        XCTAssertEqual(try JSONDecoder().decode(SavedSet.self, from: JSONEncoder().encode(saved)).log, log)
    }

    func testPlayingDeckResumesAfterTheSystemRestartsItsEngine() throws {
        let f = try Fixture(duration: 3); defer { f.cleanup() }
        f.audio.masterAudioEngine.limiterNode.bypass = true // Sample-accurate silence checks: the master limiter's lookahead tail is out of scope here.
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        XCTAssertGreaterThan(try f.peak(), 0.1)
        // A device change makes macOS stop the engine, which resets its player nodes.
        let engine = f.audio.masterAudioEngine.rawEngine
        engine.stop()
        try engine.start()
        XCTAssertLessThan(try f.peak(), 0.01, "Reproduces the silent-but-running state")
        XCTAssertTrue(f.audio.deckAGraph.isMasterPlaying)
        f.audio.deckAGraph.resumeAfterEngineRestart(role: .master)
        XCTAssertGreaterThan(try f.peak(), 0.1, "Recovery must re-queue audio from the playhead")
    }

    func testEngineRestartResumesFromThePlayheadNotTheScheduleOrigin() throws {
        let f = try Fixture(duration: 4); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        for _ in 0..<12 { _ = try f.peak() } // ~1.1 s of offline render
        let graph = f.audio.deckAGraph
        let before = graph.currentMasterPlayheadSeconds()
        XCTAssertGreaterThan(before, 0.9)
        let engine = f.audio.masterAudioEngine.rawEngine
        engine.stop()
        try engine.start()
        graph.resumeAfterEngineRestart(role: .master)
        XCTAssertEqual(graph.currentMasterPlayheadSeconds(), before, accuracy: 0.15, "The track must not jump back")
        XCTAssertGreaterThan(try f.peak(), 0.1)
    }

    func testEndedTrackReplaysWithThePlayheadBackAtTheStart() throws {
        let f = try Fixture(duration: 1); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        let graph = f.audio.deckAGraph
        graph.play()
        for _ in 0..<100 where graph.isMasterAudible { _ = try f.peak(); usleep(2000) }
        XCTAssertFalse(graph.isMasterAudible, "The track ran out")
        graph.pause()
        graph.play()
        XCTAssertGreaterThan(try f.peak(), 0.1)
        XCTAssertLessThan(graph.currentMasterPlayheadSeconds(), 0.5, "The clock must restart with the audio")
    }

    func testLoadingATrackResetsTheTempoTheLastMixLeft() throws {
        let f = try Fixture(duration: 1); defer { f.cleanup() }
        f.audio.deckAGraph.timePitchParameters = TimePitchParameters(rate: 1.04, pitchCents: 0, keyLockEnabled: true)
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        XCTAssertEqual(f.audio.deckAGraph.timePitchParameters.rate, 1)
    }

    func testRestartRecoveryIsNotATrackChangeAndHeadphonesRejoinTheMaster() throws {
        let f = try Fixture(duration: 4); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        let graph = f.audio.deckAGraph
        graph.isCueActive = true
        graph.play()
        for _ in 0..<12 { _ = try f.peak() }
        let playhead = graph.currentMasterPlayheadSeconds()
        XCTAssertGreaterThan(playhead, 0.9)
        let generation = graph.scheduleGeneration
        graph.resumeAfterEngineRestart(role: .cue)
        XCTAssertEqual(graph.cueScheduleStartSecondsForTesting, playhead, accuracy: 0.05)
        graph.resumeAfterEngineRestart(role: .master)
        XCTAssertEqual(graph.scheduleGeneration, generation, "Transitions compare this to detect a track change")
        graph.seek(to: 1)
        XCTAssertNotEqual(graph.scheduleGeneration, generation)
    }

    func testPausedDeckPlaysAfterTheSystemRestartedItsEngine() throws {
        let f = try Fixture(duration: 3); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        _ = try f.peak()
        f.audio.deckAGraph.pause() // Direct pause (the on-air safety lock guards the UI path); segment stays queued.
        let engine = f.audio.masterAudioEngine.rawEngine
        engine.stop()
        try engine.start()
        f.audio.deckAGraph.resumeAfterEngineRestart(role: .master)
        XCTAssertFalse(f.audio.deckAGraph.isMasterPlaying, "Recovery must not start a paused deck")
        f.audio.deckAGraph.play()
        XCTAssertGreaterThan(try f.peak(), 0.1, "Play after the restart must not be silent")
    }

    func testAutoGainLevelsALoadedTrackAndCanBeSwitchedOff() async throws {
        let f = try Fixture(duration: 2); defer { f.cleanup() }
        f.app.isAutoGainEnabled = true // Injected app states start with auto gain off.
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        XCTAssertTrue(f.app.isMeasuringLoudness(.deckA))
        await f.app.waitForPendingLoudness(deck: .deckA)
        // Fixture: a 0.2-amplitude ~421 Hz sine on both channels = -0.691 + 10 log10(2 x 0.02) ≈ -14.7 LUFS.
        let gain = try XCTUnwrap(f.app.autoGainDB(.deckA))
        XCTAssertEqual(gain, 0.67, accuracy: 0.2)
        XCTAssertFalse(f.app.isMeasuringLoudness(.deckA))
        XCTAssertEqual(Double(f.audio.deckAGraph.trimGainDB), gain, accuracy: 1e-4)
        XCTAssertEqual(Double(f.audio.deckAGraph.masterEQNode.globalGain), gain, accuracy: 1e-4)
        XCTAssertEqual(Double(f.audio.deckAGraph.cueEQNode.globalGain), gain, accuracy: 1e-4, "Headphones are levelled too")
        f.app.isAutoGainEnabled = false
        XCTAssertEqual(f.audio.deckAGraph.trimGainDB, 0)
        f.app.isAutoGainEnabled = true
        XCTAssertEqual(Double(f.audio.deckAGraph.trimGainDB), gain, accuracy: 1e-4)
    }

    func testTrimRampsWhileAudibleAndJumpsWhenSilent() async throws {
        let f = try Fixture(duration: 3); defer { f.cleanup() }
        let graph = f.audio.deckAGraph
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        await f.app.waitForPendingLoudness(deck: .deckA) // Its result would retarget the trim mid-test.
        graph.rampTrimGain(to: -6, duration: 0.3)
        XCTAssertEqual(graph.trimGainDB, -6, "A silent deck takes the new trim at once")
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        graph.rampTrimGain(to: 3, duration: 0.3)
        XCTAssertEqual(graph.trimGainDB, -6, accuracy: 0.5, "An audible deck must not jump")
        for _ in 0..<100 where graph.trimGainDB != 3 { try await Task.sleep(nanoseconds: 20_000_000) } // ≤ 2 s
        XCTAssertEqual(graph.trimGainDB, 3, accuracy: 1e-4)
        XCTAssertEqual(graph.masterEQNode.globalGain, 3, accuracy: 1e-4)
        graph.trimGainDB = 0 // A direct set cancels any ramp still in flight.
        XCTAssertEqual(graph.trimGainDB, 0)
    }

    func testMasterLimiterStopsEQAndGainBoostsFromClipping() throws {
        let f = try Fixture(duration: 3, clicks: true); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        // 0.9-amplitude clicks with a +12 dB trim: about 3.6 (11 dB over full scale) without a limiter.
        f.audio.deckAGraph.trimGainDB = 12
        f.app.toggleDeckPlay(deck: .deckA)
        var peak: Float = 0
        for _ in 0..<24 { peak = max(peak, try f.peak()) } // ~2.2 s: several clicks.
        XCTAssertGreaterThan(peak, 0.5, "Still loud")
        XCTAssertLessThanOrEqual(peak, 1.05, "Output must stay at full scale (lookahead limiter, not a hard brickwall)")
    }

    func testActualLoadButtonWithoutSelectionShowsReason() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try press(LibraryDeckLoadButton(appState: f.app, deck: .deckA, title: "DECK A", color: .blue).button)
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertTrue(f.app.deckLoadMessage(for: .deckA)?.contains("Select a library track") == true)
        XCTAssertNil(f.audio.deckAGraph.loadedTrackURL)
    }

    func testExplicitAnalysisProducesCacheWithoutInterruptingLoadedTransport() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        await f.app.selectTrack(relativePath: f.path).value
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        let generation = f.audio.deckAGraph.scheduleGeneration
        await f.app.analyzeTrack(relativePath: f.path, method: .dsp).value
        XCTAssertEqual(f.app.analysisStatus(for: f.path), .complete)
        let cached = try XCTUnwrap(f.app.loadedCache?.tracks[f.path])
        XCTAssertEqual(cached.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertFalse(cached.waveformMetadata.peakValues.isEmpty)
        XCTAssertFalse(cached.musicalKey.isEmpty, "The DSP pass now estimates a key as well")
        XCTAssertEqual(f.app.waveformEditorModel.currentTrack?.relativePath, f.path)
        XCTAssertEqual(f.app.deckATrack?.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertTrue(f.audio.deckAGraph.isMasterPlaying)
        XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
        XCTAssertGreaterThan(try f.peak(), 0.1)
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckB))
        XCTAssertEqual(f.app.deckBTrack?.fileFingerprint, cached.fileFingerprint)
    }

    private actor HeldAnalysisPersistence: WaveformTrackPersisting {
        let storage = WaveformPersistenceActor()
        let entered: XCTestExpectation
        let afterSave: Bool
        private var release: CheckedContinuation<Void, Never>?

        init(entered: XCTestExpectation, afterSave: Bool) {
            self.entered = entered; self.afterSave = afterSave
        }
        private func hold() async {
            await withCheckedContinuation { continuation in
                release = continuation
                entered.fulfill()
            }
        }
        func open() { release?.resume(); release = nil }
        func persistAnalysis(_ track: TrackCacheEntry, libraryRootURL: URL) async throws -> PulseDeckLibraryCache {
            if !afterSave { await hold() }
            let cache = try await storage.persistAnalysis(track, libraryRootURL: libraryRootURL)
            if afterSave { await hold() }
            return cache
        }
        func persistTrack(_ track: TrackCacheEntry, libraryRootURL: URL, intent: WaveformEditIntent) async throws -> PulseDeckLibraryCache {
            try await storage.persistTrack(track, libraryRootURL: libraryRootURL, intent: intent)
        }
    }

    func testHeldAnalysisAndNewerManualSaveKeepLatestCueOnDiskAndInUI() async throws {
        let entered = expectation(description: "Analysis saved but publication held")
        let gate = HeldAnalysisPersistence(entered: entered, afterSave: true)
        let f = try Fixture(persistence: gate); defer { f.cleanup() }
        await f.app.selectTrack(relativePath: f.path).value
        let job = f.app.analyzeTrack(relativePath: f.path, method: .dsp)
        await fulfillment(of: [entered], timeout: 5)
        let entry = try XCTUnwrap(CachePersistence.load(from: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))?.tracks[f.path])
        f.app.waveformEditorModel.loadTrack(entry)
        f.app.waveformEditorModel.setCue(.mixOut, toTime: 0.6)
        f.app.waveformEditorModel.toggleAITrimBypass()
        await gate.open()
        await job.value
        await f.app.waveformEditorModel.waitForPendingSaves()
        let saved = try XCTUnwrap(CachePersistence.load(from: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))?.tracks[f.path])
        XCTAssertEqual(saved.cueMarkers.mixOutCue, 0.6, accuracy: 0.001)
        XCTAssertTrue(saved.manualOverrides.overriddenFields.contains("cueMarkers"))
        XCTAssertEqual(f.app.loadedCache?.tracks[f.path]?.cueMarkers.mixOutCue, 0.6)
        XCTAssertEqual(f.app.waveformEditorModel.cues.mixOutCue, 0.6)
        XCTAssertEqual(saved.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
        XCTAssertTrue(saved.aiTrimBypass)
        XCTAssertTrue(saved.manualOverrides.overriddenFields.contains("aiTrimBypass"))
        let analyzed = try LocalTrackAnalyzer().analyze(url: f.root.appendingPathComponent(f.path), libraryRoot: f.root)
        _ = try await gate.storage.persistAnalysis(analyzed, libraryRootURL: f.root)
        XCTAssertEqual(CachePersistence.load(from: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))?.tracks[f.path]?.cueMarkers.mixOutCue, 0.6)
    }

    func testStopDuringTheSaveStillFinishesTheSavedAnalysis() async throws {
        let entered = expectation(description: "Analysis saved but publication held")
        let gate = HeldAnalysisPersistence(entered: entered, afterSave: true)
        let f = try Fixture(persistence: gate); defer { f.cleanup() }
        let job = f.app.analyzeTrack(relativePath: f.path, method: .dsp)
        await fulfillment(of: [entered], timeout: 5)
        job.cancel()
        await gate.open()
        await job.value
        XCTAssertEqual(f.app.analysisStatus(for: f.path), .complete, "It is on disk; the row must not spin forever")
        XCTAssertNotNil(f.app.loadedCache?.tracks[f.path])
        XCTAssertFalse(f.app.isAnalyzingLibraryTrack)
    }

    func testChangedSourceFailsAnalysisBeforeCacheWrite() async throws {
        let entered = expectation(description: "Analysis held before persistence")
        let gate = HeldAnalysisPersistence(entered: entered, afterSave: false)
        let f = try Fixture(persistence: gate); defer { f.cleanup() }
        let job = f.app.analyzeTrack(relativePath: f.path, method: .dsp)
        await fulfillment(of: [entered], timeout: 5)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: f.root.appendingPathComponent(f.path).path)
        await gate.open()
        await job.value
        guard case .failed(let message) = f.app.analysisStatus(for: f.path) else { return XCTFail("Changed source must fail") }
        XCTAssertTrue(message.contains("changed"))
        XCTAssertNil(f.app.loadedCache)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName).path))
    }

    func testRootChangeCancelsHeldAnalysisWithoutPublishingOrWritingOldCache() async throws {
        let entered = expectation(description: "Analysis held before root change")
        let gate = HeldAnalysisPersistence(entered: entered, afterSave: false)
        let f = try Fixture(persistence: gate); defer { f.cleanup() }
        let job = f.app.analyzeTrack(relativePath: f.path, method: .dsp)
        await fulfillment(of: [entered], timeout: 5)
        let other = f.root.appendingPathComponent("another-library", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        f.app.libraryRootURL = other
        f.app.waveformEditorModel.updateLibraryRoot(other)
        await gate.open()
        await job.value
        XCTAssertNil(f.app.loadedCache)
        XCTAssertNil(f.app.analysisStatus(for: f.path))
        XCTAssertFalse(f.app.isAnalyzingLibraryTrack)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName).path))
    }

    func testUnanalyzedMP3LoadsThroughActualDeckBButtonAndRenders() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let path = "00_Private/fresh.mp3"
        let encoded = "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"
        // Generated 440 Hz / 0.5 s / mono 22050 Hz / 32 kbps MP3. No runtime encoder dependency.
        try XCTUnwrap(Data(base64Encoded: encoded)).write(to: f.root.appendingPathComponent(path))
        try press(LibraryTrackSelectionButton(appState: f.app, relativePath: path) { Text("fresh.mp3") }.button)
        try press(LibraryDeckLoadButton(appState: f.app, deck: .deckB, title: "DECK B", color: .red).button)
        await f.app.waitForPendingDeckLoad(deck: .deckB)
        XCTAssertEqual(f.audio.deckBGraph.loadedTrackURL, f.root.appendingPathComponent(path))
        XCTAssertGreaterThan(f.app.deckBTrack?.duration ?? 0, 0.4)
        XCTAssertNil(f.app.loadedCache)
        XCTAssertTrue(f.app.isMasterSafetyLockEnabled)
        f.app.updateCrossfader(position: 1)
        f.app.toggleDeckPlay(deck: .deckB)
        XCTAssertGreaterThan(try f.peak(), 0.03)
    }
    func testActualAnalyzeButtonStartsExplicitLocalWork() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try press(LibraryTrackAnalysisButton(appState: f.app, relativePath: f.path).button)
        XCTAssertTrue(f.app.isAnalyzingLibraryTrack)
        XCTAssertEqual(f.app.analysisStatus(for: f.path), .running)
        await f.app.analyzeTrack(relativePath: f.path, method: .dsp).value
        XCTAssertEqual(f.app.analysisStatus(for: f.path), .complete)
        XCTAssertFalse(f.app.isAnalyzingLibraryTrack)
        XCTAssertNotNil(f.app.loadedCache?.tracks[f.path])
    }

    func testAnalysisCompletionCannotReplaceNewerSelectedEditor() async throws {
        let entered = expectation(description: "Analysis held before changing selection")
        let gate = HeldAnalysisPersistence(entered: entered, afterSave: false)
        let f = try Fixture(persistence: gate); defer { f.cleanup() }
        let otherPath = "00_Private/other.wav"
        try FileManager.default.copyItem(at: f.root.appendingPathComponent(f.path), to: f.root.appendingPathComponent(otherPath))
        let other = try LocalTrackAnalyzer().analyze(url: f.root.appendingPathComponent(otherPath), libraryRoot: f.root)
        try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: [otherPath: other]),
                                        to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
        await f.app.selectTrack(relativePath: f.path).value
        let job = f.app.analyzeTrack(relativePath: f.path, method: .dsp)
        await fulfillment(of: [entered], timeout: 5)
        await f.app.selectTrack(relativePath: otherPath).value
        f.app.waveformEditorModel.zoomLevel = 2
        f.app.waveformEditorModel.playheadPosition = 0.4
        await gate.open()
        await job.value
        XCTAssertEqual(f.app.waveformEditorModel.currentTrack?.relativePath, otherPath)
        XCTAssertEqual(f.app.waveformEditorModel.zoomLevel, 2)
        XCTAssertEqual(f.app.waveformEditorModel.playheadPosition, 0.4)
        XCTAssertNotNil(f.app.loadedCache?.tracks[f.path])
        XCTAssertNotNil(f.app.loadedCache?.tracks[otherPath])
    }

    func testMalformedCacheAnalysisFailurePreservesBytesAndDoesNotBlockLoading() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let cache = f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName)
        let original = Data("malformed cache must remain untouched".utf8)
        try original.write(to: cache)
        await f.app.analyzeTrack(relativePath: f.path, method: .dsp).value
        guard case .failed(let reason) = f.app.analysisStatus(for: f.path) else { return XCTFail("Expected actionable analysis error") }
        XCTAssertTrue(reason.contains("schema validation"))
        XCTAssertEqual(try Data(contentsOf: cache), original)
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, f.root.appendingPathComponent(f.path))
    }

    /// Holds background preparation until the test releases it.
    private actor PreparationGate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var started: [String] = []
        private var released = false
        func enter(_ path: String) async {
            started.append(path)
            guard !released else { return } // A late entrant must not hang the test.
            await withCheckedContinuation { waiters.append($0) }
        }
        func startedPaths() -> [String] { started }
        func releaseAll() { released = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
    }

    private func waitUntilStarted(_ gate: PreparationGate, count: Int) async {
        for _ in 0..<400 where await gate.startedPaths().count < count { try? await Task.sleep(nanoseconds: 5_000_000) }
        let started = await gate.startedPaths().count
        XCTAssertEqual(started, count, "Background preparation never started")
    }

    func testDeckLoadPreparesOffMainAndDropsResultAfterRootChange() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let gate = PreparationGate()
        f.app.beforeDeckLoadPreparationForTesting = { await gate.enter($0) }
        f.app.selectedTrackPath = f.path
        f.app.loadSelectedTrackIntoDeck(deck: .deckA)
        await waitUntilStarted(gate, count: 1)
        XCTAssertEqual(f.app.deckLoadMessage(for: .deckA), "Loading \(f.path)…", "UI stays responsive while the file opens")
        XCTAssertNil(f.audio.deckAGraph.loadedTrackURL)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryWorkflow-other-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        // Captures the in-flight task now; the root change below drops it from AppState.
        let stale = Task { await f.app.waitForPendingDeckLoad(deck: .deckA) }
        await Task.yield()
        f.app.libraryRootURL = other
        await gate.releaseAll()
        await stale.value
        XCTAssertNil(f.audio.deckAGraph.loadedTrackURL, "A load from the old root must not reach the deck")
        XCTAssertNil(f.app.deckATrack)
    }

    func testNewerDeckLoadWinsOverSlowerEarlierOne() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let second = "00_Private/second.wav"
        try FileManager.default.copyItem(at: f.root.appendingPathComponent(f.path), to: f.root.appendingPathComponent(second))
        let gate = PreparationGate()
        f.app.beforeDeckLoadPreparationForTesting = { await gate.enter($0) }
        XCTAssertTrue(f.app.startTrackLoad(relativePath: f.path, deck: .deckA))
        await waitUntilStarted(gate, count: 1)
        XCTAssertTrue(f.app.startTrackLoad(relativePath: second, deck: .deckA))
        await waitUntilStarted(gate, count: 2)
        await gate.releaseAll()
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, f.root.appendingPathComponent(second))
        XCTAssertEqual(f.app.deckATrack?.relativePath, second)
    }

    func testAutomaticLoadSkipsADeckTheDJStartedWhileTheFileOpened() async throws {
        let f = try Fixture(duration: 2); defer { f.cleanup() }
        let second = "00_Private/second.wav"
        try FileManager.default.copyItem(at: f.root.appendingPathComponent(f.path), to: f.root.appendingPathComponent(second))
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        f.app.setMasterSafetyLockEnabled(false) // The lock must not be what protects the live deck.
        let gate = PreparationGate()
        f.app.beforeDeckLoadPreparationForTesting = { await gate.enter($0) }
        XCTAssertTrue(f.app.startTrackLoad(relativePath: second, deck: .deckA, onlyIfIdle: true))
        await waitUntilStarted(gate, count: 1)
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        XCTAssertTrue(f.audio.deckAGraph.isMasterPlaying)
        await gate.releaseAll()
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, f.root.appendingPathComponent(f.path), "The playing track keeps going")
        XCTAssertTrue(f.audio.deckAGraph.isMasterPlaying)
        XCTAssertNil(f.app.deckLoadMessage(for: .deckA))
    }

    func testSymlinkedTrackInsideTheLibraryLoadsAndOneOutsideIsRefused() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let linked = "00_Private/linked.wav"
        try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent(linked), withDestinationURL: f.root.appendingPathComponent(f.path))
        XCTAssertTrue(f.app.startTrackLoad(relativePath: linked, deck: .deckA))
        await f.app.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(f.app.deckATrack?.relativePath, linked, "The scanner lists linked tracks, so Load must accept them")
        XCTAssertNil(f.app.deckLoadMessage(for: .deckA))
        let entry = try LocalTrackAnalyzer().analyze(url: LibraryTrackSource.url(relativePath: linked, root: f.root), libraryRoot: f.root)
        XCTAssertEqual(entry.relativePath, linked, "Analysis is cached under the link the crate shows")

        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryWorkflow-outside-" + UUID().uuidString + ".wav")
        try FileManager.default.copyItem(at: f.root.appendingPathComponent(f.path), to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let escaping = "00_Private/escaping.wav"
        try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent(escaping), withDestinationURL: outside)
        XCTAssertThrowsError(try LibraryTrackSource.url(relativePath: escaping, root: f.root))
    }

    func testProgrammaticLoadPreservesKeyboardFocusWhileDropFocusesItsTarget() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.app.focusMasterDeck(.deckA)
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckB))
        XCTAssertEqual(f.app.focusedMasterDeck, .deckA)
        XCTAssertTrue(f.app.loadDroppedTracks([LibraryTrackTransfer(libraryRoot: f.root, relativePath: f.path)], deck: .deckB))
        await f.app.waitForPendingDeckLoad(deck: .deckB)
        XCTAssertEqual(f.app.focusedMasterDeck, .deckB)
    }

    func testFinalizedEmptyWAVRejectedAndFinalizedAudioLoads() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let path = "00_Private/finalized.wav"
        let url = f.root.appendingPathComponent(path)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        try autoreleasepool {
            _ = try AVAudioFile(forWriting: url, settings: format.settings)
        }
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 0)
        XCTAssertThrowsError(try LibraryTrackSource.metadata(at: url, relativePath: path))
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410))
            buffer.frameLength = buffer.frameCapacity
            try writer.write(from: buffer)
        }
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 4410)
        XCTAssertTrue(f.app.loadTrack(relativePath: path, deck: .deckA))
        XCTAssertEqual(f.app.deckATrack?.duration ?? 0, 0.1, accuracy: 0.001)
    }

    func testAnalysisInNewRootCannotRelabelDeckStillLoadedFromOldRoot() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        let original = try XCTUnwrap(f.app.deckATrack)
        let originalURL = try XCTUnwrap(f.audio.deckAGraph.loadedTrackURL)
        let other = f.root.appendingPathComponent("another-library", isDirectory: true)
        try FileManager.default.createDirectory(at: other.appendingPathComponent("00_Private"), withIntermediateDirectories: true)
        let copiedURL = other.appendingPathComponent(f.path)
        try FileManager.default.copyItem(at: originalURL, to: copiedURL)
        // Equal bytes/mtime/size can exist in different libraries; root identity still matters.
        XCTAssertEqual(try LibraryTrackSource.fingerprint(at: copiedURL), original.fileFingerprint)
        f.app.libraryRootURL = other
        await f.app.analyzeTrack(relativePath: f.path, method: .dsp).value
        XCTAssertEqual(f.app.analysisStatus(for: f.path), .complete)
        XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, originalURL)
        XCTAssertEqual(f.app.deckATrack, original, "New-root analysis must not relabel an old-root loaded deck")
    }

    private func cachedEntry(root: URL, path: String, fingerprint: String? = nil) throws -> TrackCacheEntry {
        let analyzed = try LocalTrackAnalyzer().analyze(url: root.appendingPathComponent(path), libraryRoot: root)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(analyzed)) as? [String: Any])
        object["bpm"] = 120.0
        object["beatGrid"] = ["firstBeatOffsetSeconds": 0.0, "beatIntervalSeconds": 0.5, "beatTimestamps": [0.0, 0.5]]
        object["cueMarkers"] = ["startTrimCue": 0.0, "vocalEntryCue": 0.2, "mixOutCue": 0.5, "endTrimCue": 1.0]
        if let fingerprint { object["fileFingerprint"] = fingerprint }
        return try JSONDecoder().decode(TrackCacheEntry.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func replaceAudio(at url: URL) throws {
        let oldDate = try XCTUnwrap(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try autoreleasepool {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = buffer.frameCapacity
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<Int(buffer.frameLength) {
                let sample = Float(sin(Double(frame) * 0.13) * 0.05)
                channels[0][frame] = sample; channels[1][frame] = sample
            }
            try file.write(from: buffer)
        }
        try FileManager.default.setAttributes([.modificationDate: oldDate.addingTimeInterval(10)], ofItemAtPath: url.path)
    }

    func testSamePathEqualDurationReplacementDoesNotReuseOldStatOrSHAAnalysis() async throws {
        for useSHA in [false, true] {
            let f = try Fixture(); defer { f.cleanup() }
            let url = f.root.appendingPathComponent(f.path)
            let old = try cachedEntry(root: f.root, path: f.path, fingerprint: useSHA ? sha256(url) : nil)
            let otherPath = "00_Private/other.wav"
            try FileManager.default.copyItem(at: url, to: f.root.appendingPathComponent(otherPath))
            let other = try cachedEntry(root: f.root, path: otherPath)
            try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: [f.path: old, otherPath: other]),
                                            to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
            try replaceAudio(at: url)
            XCTAssertNotEqual(try LibraryTrackSource.fingerprint(at: url), old.fileFingerprint)
            await f.app.selectTrack(relativePath: f.path).value
            try press(LibraryDeckLoadButton(appState: f.app, deck: .deckA, title: "DECK A", color: .blue).button)
            await f.app.waitForPendingDeckLoad(deck: .deckA)
            await f.app.waitForPendingDeckAnalysisValidation(deck: .deckA)
            XCTAssertEqual(f.audio.deckAGraph.loadedTrackURL, url)
            XCTAssertEqual(f.app.deckATrack?.duration ?? 0, old.duration, accuracy: 0.001)
            XCTAssertEqual(f.app.deckATrack?.bpm, 0, "Changed audio must not inherit the previous track's tempo")
            XCTAssertEqual(f.app.deckATrack?.fileFingerprint, try LibraryTrackSource.fingerprint(at: url))
            XCTAssertTrue(f.app.deckATrack?.beatGrid.beatTimestamps.isEmpty == true)
            XCTAssertTrue(f.app.loadTrack(relativePath: otherPath, deck: .deckB))
            f.app.updateCrossfader(position: 0)
            f.app.toggleDeckPlay(deck: .deckA)
            f.app.transitionMacroStyle = .hardCutOnDrop
            f.app.transitionPhraseBars = 1
            XCTAssertFalse(f.app.transitionIsReady, "Automation must not consume the previous file's analysis")
            XCTAssertTrue(f.app.transitionReadinessMessage?.contains("Analyze") == true)
            let peak = try f.peak()
            XCTAssertGreaterThan(peak, 0.02)
            XCTAssertLessThan(peak, 0.08, "The loaded PCM must come from the new quieter file")
        }
    }

    func testMatchingStatAndSHAAnalysisRetainedWithoutChangingGraphSchedule() async throws {
        for useSHA in [false, true] {
            let f = try Fixture(); defer { f.cleanup() }
            let url = f.root.appendingPathComponent(f.path)
            let entry = try cachedEntry(root: f.root, path: f.path, fingerprint: useSHA ? sha256(url) : nil)
            try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: [f.path: entry]),
                                            to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
            await f.app.selectTrack(relativePath: f.path).value
            XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
            let generation = f.audio.deckAGraph.scheduleGeneration
            if useSHA {
                XCTAssertEqual(f.app.deckATrack?.bpm, 0, "Full-file SHA checking must not block loading")
                XCTAssertTrue(f.app.deckLoadMessage(for: .deckA)?.contains("Checking") == true)
            }
            await f.app.waitForPendingDeckAnalysisValidation(deck: .deckA)
            XCTAssertEqual(f.app.deckATrack?.fileFingerprint, entry.fileFingerprint)
            XCTAssertEqual(f.app.deckATrack?.bpm, 120)
            XCTAssertEqual(f.app.deckATrack?.beatGrid, entry.beatGrid)
            XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
            if useSHA {
                // Reanalysis uses the other supported fingerprint representation; adoption
                // must still recognize the actual loaded source rather than its cache encoding.
                await f.app.analyzeTrack(relativePath: f.path, method: .dsp).value
                XCTAssertEqual(f.app.analysisStatus(for: f.path), .complete)
                XCTAssertEqual(f.app.deckATrack?.fileFingerprint, try LibraryTrackSource.fingerprint(at: url))
                XCTAssertEqual(f.app.deckATrack?.analyzerVersion, LocalTrackAnalyzer.analyzerVersion)
                XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
            }
        }
    }

    func testSHARejectsChangedContentEvenWhenSizeAndModificationTimeArePreserved() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let url = f.root.appendingPathComponent(f.path)
        let oldDate = try XCTUnwrap(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let oldStat = try LibraryTrackSource.fingerprint(at: url)
        let oldSHA = try sha256(url)
        let cached = try cachedEntry(root: f.root, path: f.path, fingerprint: oldSHA)
        try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: [f.path: cached]),
                                        to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
        try replaceAudio(at: url)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        XCTAssertEqual(try LibraryTrackSource.fingerprint(at: url), oldStat)
        XCTAssertNotEqual(try sha256(url), oldSHA)
        await f.app.selectTrack(relativePath: f.path).value
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        await f.app.waitForPendingDeckAnalysisValidation(deck: .deckA)
        XCTAssertEqual(f.app.deckATrack?.bpm, 0)
        XCTAssertEqual(f.app.deckATrack?.fileFingerprint, oldStat)
        XCTAssertTrue(f.app.deckLoadMessage(for: .deckA)?.contains("stale") == true)
    }

    private actor FingerprintGate {
        let entered: XCTestExpectation
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ entered: XCTestExpectation) { self.entered = entered }
        func hold() async {
            await withCheckedContinuation {
                continuation = $0
                entered.fulfill()
            }
        }
        func open() { continuation?.resume(); continuation = nil }
    }

    func testCancelledSHAVerificationCannotPublishAfterReplacementOrRootChange() async throws {
        for changeRoot in [false, true] {
            let f = try Fixture(); defer { f.cleanup() }
            let url = f.root.appendingPathComponent(f.path)
            let entry = try cachedEntry(root: f.root, path: f.path, fingerprint: sha256(url))
            let otherPath = "00_Private/other.wav"
            try FileManager.default.copyItem(at: url, to: f.root.appendingPathComponent(otherPath))
            let other = try cachedEntry(root: f.root, path: otherPath)
            try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: [f.path: entry, otherPath: other]),
                                            to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
            await f.app.selectTrack(relativePath: f.path).value
            let entered = expectation(description: "SHA verification held off MainActor")
            let gate = FingerprintGate(entered)
            f.app.beforeCachedFingerprintValidationForTesting = { await gate.hold() }
            XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
            let completion = Task { await f.app.waitForPendingDeckAnalysisValidation(deck: .deckA) }
            await fulfillment(of: [entered], timeout: 5)
            if changeRoot {
                f.app.libraryRootURL = f.root.appendingPathComponent("another-root")
            } else {
                XCTAssertTrue(f.app.loadTrack(relativePath: otherPath, deck: .deckA))
            }
            let before = f.app.deckATrack
            let generation = f.audio.deckAGraph.scheduleGeneration
            await gate.open()
            await completion.value
            XCTAssertEqual(f.app.deckATrack, before)
            XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
            if !changeRoot { XCTAssertEqual(f.app.deckATrack?.relativePath, otherPath) }
        }
    }

    func testUnchangedPythonSHAReanalysisRefreshesBothDecksAndReadinessWithoutReload() async throws {
        let f = try Fixture(duration: 30, clicks: true); defer { f.cleanup() }
        let otherPath = "00_Private/other.wav"
        try FileManager.default.copyItem(at: f.root.appendingPathComponent(f.path), to: f.root.appendingPathComponent(otherPath))
        var tracks: [String: TrackCacheEntry] = [:]
        for path in [f.path, otherPath] {
            var entry = try LocalTrackAnalyzer().analyze(url: f.root.appendingPathComponent(path), libraryRoot: f.root)
            XCTAssertEqual(entry.bpm, 120, accuracy: 0.1)
            entry.cueMarkers = CueMarkers(startTrimCue: 0, vocalEntryCue: 0.2, mixOutCue: 20, endTrimCue: 30)
            entry.manualOverrides = ManualOverrides(isManual: true, overriddenFields: ["cueMarkers"])
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            object["fileFingerprint"] = try sha256(f.root.appendingPathComponent(path))
            tracks[path] = try JSONDecoder().decode(TrackCacheEntry.self, from: JSONSerialization.data(withJSONObject: object))
        }
        try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: tracks),
                                        to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
        await f.app.selectTrack(relativePath: f.path).value
        XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
        XCTAssertTrue(f.app.loadTrack(relativePath: otherPath, deck: .deckB))
        await f.app.waitForPendingDeckAnalysisValidation(deck: .deckA)
        await f.app.waitForPendingDeckAnalysisValidation(deck: .deckB)
        f.app.updateCrossfader(position: 0)
        f.app.toggleDeckPlay(deck: .deckA)
        f.app.transitionMacroStyle = .filterEchoWash
        f.app.transitionPhraseBars = 1
        XCTAssertNil(f.app.transitionReadinessMessage)
        let a = f.audio.deckAGraph.scheduleGeneration
        let b = f.audio.deckBGraph.scheduleGeneration
        for path in [f.path, otherPath] { await f.app.analyzeTrack(relativePath: path, method: .dsp).value }
        XCTAssertEqual(f.app.deckATrack?.fileFingerprint, try LibraryTrackSource.fingerprint(at: f.root.appendingPathComponent(f.path)))
        XCTAssertEqual(f.app.deckBTrack?.fileFingerprint, try LibraryTrackSource.fingerprint(at: f.root.appendingPathComponent(otherPath)))
        XCTAssertNil(f.app.transitionReadinessMessage, "An encoding change must not revoke unchanged audio's measured readiness")
        XCTAssertTrue(f.audio.deckAGraph.isMasterPlaying)
        XCTAssertFalse(f.audio.deckBGraph.isMasterPlaying)
        XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, a)
        XCTAssertEqual(f.audio.deckBGraph.scheduleGeneration, b)
        XCTAssertEqual(f.app.deckATrack?.cueMarkers.mixOutCue, 20)
        XCTAssertEqual(f.app.deckBTrack?.cueMarkers.mixOutCue, 20)
    }

    func testHeldSHAAdoptionUsesCurrentManualEditsAndCannotOverwriteNewLocalAnalysis() async throws {
        for reanalyze in [false, true] {
            let f = try Fixture(); defer { f.cleanup() }
            let url = f.root.appendingPathComponent(f.path)
            let cached = try cachedEntry(root: f.root, path: f.path, fingerprint: sha256(url))
            try CachePersistence.saveAtomic(cache: PulseDeckLibraryCache(tracks: [f.path: cached]),
                                            to: f.root.appendingPathComponent(PulseDeckCoreConfig.cacheFileName))
            await f.app.selectTrack(relativePath: f.path).value
            let entered = expectation(description: "SHA held before current cache publication")
            let gate = FingerprintGate(entered)
            f.app.beforeCachedFingerprintValidationForTesting = { await gate.hold() }
            XCTAssertTrue(f.app.loadTrack(relativePath: f.path, deck: .deckA))
            let completion = Task { await f.app.waitForPendingDeckAnalysisValidation(deck: .deckA) }
            await fulfillment(of: [entered], timeout: 5)
            f.app.waveformEditorModel.setCue(.mixOut, toTime: 0.7)
            f.app.waveformEditorModel.toggleAITrimBypass()
            await f.app.waveformEditorModel.waitForPendingSaves()
            if reanalyze { await f.app.analyzeTrack(relativePath: f.path, method: .dsp).value }
            let latest = try XCTUnwrap(f.app.loadedCache?.tracks[f.path])
            let generation = f.audio.deckAGraph.scheduleGeneration
            await gate.open()
            await completion.value
            XCTAssertEqual(f.app.deckATrack?.cueMarkers, latest.cueMarkers)
            XCTAssertEqual(f.app.deckATrack?.aiTrimBypass, latest.aiTrimBypass)
            XCTAssertEqual(f.app.deckATrack?.fileFingerprint, latest.fileFingerprint)
            XCTAssertEqual(f.audio.deckAGraph.scheduleGeneration, generation)
        }
    }

    func testPythonRawAudioSHA256GoldenVectorStreamsBeyondOneChunk() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let url = f.root.appendingPathComponent("raw-fingerprint-vector.bin")
        let block = Data((0...255).map(UInt8.init))
        var data = Data()
        for _ in 0..<4097 { data.append(block) }
        data.append(contentsOf: [0, 255, 17])
        try data.write(to: url)
        // Generated by the actual scripts/analyze_library.py::_fingerprint function over these raw bytes.
        let expected = "cfa405188b1bedf92e5e70587a4699860fca4b536f78c367161e4cac91f59d15"
        let identity = try LibraryTrackSource.identity(at: url)
        let matched = try await Task.detached {
            try LibraryTrackSource.matchesSHA256(expected, at: url, identity: identity)
        }.value
        XCTAssertTrue(matched)
    }

}
