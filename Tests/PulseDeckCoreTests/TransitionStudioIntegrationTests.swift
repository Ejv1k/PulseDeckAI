import XCTest
import Combine
import AVFoundation
import CoreAudio
@testable import PulseDeckCore
@testable import PulseDeckAI

final class TransitionStudioIntegrationTests: XCTestCase {
    private var coordinator: AudioEngineCoordinator!
    private var appState: AppState!
    private var fixtureRoot: URL!

    override func tearDown() async throws {
        await appState?.cancelTransition()
        coordinator?.stop()
        coordinator = nil
        appState = nil
        if let fixtureRoot {
            try? FileManager.default.removeItem(at: fixtureRoot)
        }
        fixtureRoot = nil
        try await super.tearDown()
    }

    @MainActor
    private func prepareStudio(startTrimCueA: Double = 0, bpmB: Double = 120, secondsOfB: Double = 30, analyzedExtras: [String] = []) throws {
        fixtureRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        let trackA = fixtureRoot.appendingPathComponent("deck-a.wav")
        let trackB = fixtureRoot.appendingPathComponent("deck-b.wav")
        try createAudioFile(at: trackA, duration: 30)
        try createAudioFile(at: trackB, duration: secondsOfB)

        let hardware = MockAudioHardware()
        hardware.addDevice(
            id: 101,
            uid: "transition-test-output",
            name: "Offline Test Output",
            manufacturer: "PulseDeck Tests",
            outputChannels: 2,
            sampleRate: 44100,
            transportType: 0
        )
        hardware.setDefaultOutputID(101)
        coordinator = AudioEngineCoordinator(hal: hardware)
        try coordinator.monitor.performOnControlQueue {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            try coordinator.masterAudioEngine.rawEngine.enableManualRenderingMode(
                .offline,
                format: format,
                maximumFrameCount: 4096
            )
            try coordinator.cueAudioEngine.rawEngine.enableManualRenderingMode(
                .offline,
                format: format,
                maximumFrameCount: 4096
            )
        }
        try coordinator.start()

        let entryA = try makeEntry(path: "deck-a.wav", startTrimCue: startTrimCueA)
        let entryB = try makeEntry(path: "deck-b.wav", bpm: bpmB)
        var tracks = [entryA.relativePath: entryA, entryB.relativePath: entryB]
        for path in analyzedExtras {
            try createAudioFile(at: fixtureRoot.appendingPathComponent(path), duration: 30)
            tracks[path] = try makeEntry(path: path)
        }
        let cache = PulseDeckLibraryCache(tracks: tracks)
        appState = AppState(
            libraryRootURL: fixtureRoot,
            waveformEditorModel: WaveformEditorModel(libraryRootURL: fixtureRoot),
            loadedCache: cache,
            audioCoordinator: coordinator,
            startCoordinator: false
        )
    }

    @MainActor
    func testAStyleThatWorksIsSuggestedWhenTemposAreTooFarApart() async throws {
        try prepareStudio(bpmB: 140)
        XCTAssertNil(appState.suggestedTransitionStyle, "Nothing to suggest before both tracks are loaded")
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        appState.transitionPhraseBars = 8
        XCTAssertNil(appState.suggestedTransitionStyle, "Nothing plays yet: no style would work")
        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertEqual(appState.transitionReadinessMessage, "Tempos are too far apart for Bass Swap (120 and 140 BPM)")
        XCTAssertEqual(appState.suggestedTransitionStyle, .filterEchoWash)
        appState.transitionMacroStyle = .filterEchoWash
        XCTAssertTrue(appState.transitionIsReady)
        XCTAssertNil(appState.suggestedTransitionStyle)
        await appState.toggleAutoPilot()
        XCTAssertTrue(appState.isAutoPilotArmed)
        appState.transitionMacroStyle = .beatSyncedBassSwap
        XCTAssertNil(appState.suggestedTransitionStyle, "No suggestion while a mix is waiting")
    }

    @MainActor
    func testMixControlsRedrawOnceWhenThePlayingTrackBecomesMixable() async throws {
        try prepareStudio(startTrimCueA: 2)
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertEqual(appState.transitionReadinessMessage, "Too early in the track to mix")
        appState.refreshMixReadiness()
        // The track plays past its start point on its own: nothing else in the app changes.
        coordinator.deckAGraph.seek(to: 5)
        var redraws = 0
        let watch = appState.objectWillChange.sink { redraws += 1 }
        appState.refreshMixReadiness()
        XCTAssertTrue(appState.transitionIsReady)
        XCTAssertEqual(redraws, 1)
        appState.refreshMixReadiness()
        XCTAssertEqual(redraws, 1, "No redraw while nothing changed")
        watch.cancel()
    }

    @MainActor
    func testReadinessAndManualDispatchCancellationUseLoadedDecks() async throws {
        try prepareStudio()
        XCTAssertFalse(appState.transitionIsReady)
        XCTAssertEqual(appState.transitionReadinessMessage, "Load a track on both decks")

        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        XCTAssertEqual(appState.transitionReadinessMessage, "Play one track first")

        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertTrue(appState.transitionIsReady)
        appState.transitionMacroStyle = .filterEchoWash
        appState.transitionPhraseBars = 8
        await appState.executeTransition()

        guard case .inProgress(let style, _) = appState.activeTransitionState else {
            return XCTFail("Expected production transition service to enter progress")
        }
        XCTAssertEqual(style, .filterEchoWash(durationSeconds: 16, echoSend: 0.5))
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckBGraph.volume, 0)

        let incomingGeneration = coordinator.deckBGraph.scheduleGeneration
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.toggleDeckPlay(deck: .deckB)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, incomingGeneration)
        XCTAssertEqual(coordinator.deckBGraph.volume, 0, "Manual controls must not override automation")
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)

        await appState.cancelTransition()
        XCTAssertEqual(appState.activeTransitionState, .cancelled)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.crossfaderPosition, 0.5, accuracy: 0.001)

        appState.setDeckCueActive(deck: .deckB, active: true)
        let cueGain = coordinator.deckBGraph.cueFaderNode.outputVolume
        appState.updateCrossfader(position: 1.0)
        appState.toggleDeckPlay(deck: .deckB)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckBGraph.masterFaderNode.outputVolume, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.crossfaderPosition, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckBGraph.cueFaderNode.outputVolume, cueGain)
        XCTAssertTrue(coordinator.deckBGraph.isCueActive)
        try assertAudibleMasterPCM()
        try assertAudiblePCM(coordinator.cueAudioEngine.rawEngine)
    }

    @MainActor
    func testDeckThatPlayedToItsEndShowsPlayAgain() async throws {
        try prepareStudio()
        nonisolated(unsafe) var finish: (() -> Void)?
        coordinator.deckAGraph.segmentCompletionObserverForTesting = { role, completion in
            if role == .master { finish = completion }
        }
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertTrue(appState.isDeckAPlaying)
        appState.settleDecksThatPlayedToTheEnd()
        XCTAssertTrue(appState.isDeckAPlaying, "A deck that is still sending audio is left alone")

        try XCTUnwrap(finish)() // The player reports the scheduled audio has run out.
        appState.settleDecksThatPlayedToTheEnd()
        XCTAssertTrue(appState.isDeckAPlaying, "One check is not enough: the last frames may still be playing")
        appState.settleDecksThatPlayedToTheEnd()
        XCTAssertFalse(appState.isDeckAPlaying)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)

        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertTrue(appState.isDeckAPlaying, "The next press plays the track again")
        coordinator.monitor.performOnControlQueue { coordinator.deckAGraph.segmentCompletionObserverForTesting = nil }
    }

    @MainActor
    func testAutoPilotArmsAtMixOutAndDisarmsWithoutChangingDeckIntent() async throws {
        try prepareStudio()
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.toggleDeckPlay(deck: .deckA)

        appState.transitionPhraseBars = 8
        XCTAssertNil(appState.autoPilotReadinessMessage)
        await appState.toggleAutoPilot()
        XCTAssertTrue(appState.isAutoPilotArmed)
        for deck in [DeckIdentifier.deckA, .deckB] { await appState.waitForPendingLoudness(deck: deck) }
        try await Task.sleep(for: .milliseconds(100))
        var redraws = 0
        let observer = appState.objectWillChange.sink { redraws += 1 }
        try await Task.sleep(for: .milliseconds(350)) // Several polls of an unchanged, waiting mix.
        observer.cancel()
        XCTAssertEqual(redraws, 0, "Waiting for the cue must not redraw the window ten times a second")
        if case .armed(_, let trigger) = appState.activeTransitionState {
            XCTAssertEqual(trigger, 10, accuracy: 0.001)
        } else {
            XCTFail("Expected AutoPilot armed at outgoing mix-out cue")
        }

        let incomingGeneration = coordinator.deckBGraph.scheduleGeneration
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.toggleDeckPlay(deck: .deckB)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, incomingGeneration)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)

        await appState.toggleAutoPilot()
        XCTAssertFalse(appState.isAutoPilotArmed)
        XCTAssertEqual(appState.activeTransitionState, .idle)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertNil(appState.transitionErrorMessage)
    }

    @MainActor
    func testAutoPilotArmsBeforeOutgoingStartTrimWhenFutureMixOutPlanFits() async throws {
        try prepareStudio(startTrimCueA: 2)
        XCTAssertEqual(appState.autoPilotReadinessMessage, "Load a track on both decks")
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.transitionMacroStyle = .filterEchoWash
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)

        XCTAssertLessThan(coordinator.deckAGraph.currentMasterPlayheadSeconds(), 2)
        XCTAssertNotNil(appState.transitionReadinessMessage, "Immediate execution must still reject a trigger before start trim")
        XCTAssertFalse(appState.transitionIsReady)
        await appState.executeTransition()
        XCTAssertNotNil(appState.transitionErrorMessage)
        let rejectedManual = await coordinator.transitionExecutionService.currentSnapshot()
        XCTAssertEqual(rejectedManual.state, .idle)

        appState.transitionPhraseBars = 16
        await appState.toggleAutoPilot()
        let shortened = await coordinator.transitionExecutionService.currentSnapshot()
        let shortPlan = try TransitionPlanner().plan(try XCTUnwrap(shortened.armedRequest))
        XCTAssertEqual(shortPlan.endTimestampSeconds, 26, accuracy: 0.001, "16 bars would run past the end trim, so 8 are used")
        await appState.toggleAutoPilot()
        XCTAssertFalse(appState.isAutoPilotArmed)

        appState.transitionPhraseBars = 8
        XCTAssertNil(appState.autoPilotReadinessMessage, "ARM must validate the future mix-out plan independently")

        await appState.toggleAutoPilot()
        XCTAssertNil(appState.transitionErrorMessage)
        XCTAssertTrue(appState.isAutoPilotArmed)
        guard case .armed(_, let trigger) = appState.activeTransitionState else {
            return XCTFail("AutoPilot must arm before the outgoing start-trim cue")
        }
        XCTAssertEqual(trigger, 10, accuracy: 0.001)
        let snapshot = await coordinator.transitionExecutionService.currentSnapshot()
        let plan = try TransitionPlanner().plan(try XCTUnwrap(snapshot.armedRequest))
        XCTAssertEqual(plan.startTimestampSeconds, 10, accuracy: 0.001)
        XCTAssertEqual(plan.endTimestampSeconds, 26, accuracy: 0.001)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.crossfaderPosition, 0.5, accuracy: 0.001)
    }

    @MainActor
    func testDisarmAfterAutoPilotFiresStillObservesCompletionAndUnlocksControls() async throws {
        try prepareStudio()
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.transitionMacroStyle = .filterEchoWash
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        await appState.toggleAutoPilot()
        XCTAssertTrue(appState.isAutoPilotArmed)

        let service = coordinator.transitionExecutionService
        let fired = DispatchSemaphore(value: 0)
        let fireTask = Task.detached {
            defer { fired.signal() }
            return try await service.advance(to: 10)
        }
        // Hold MainActor until the production actor fires. The UI observer cannot
        // publish the new state before DISARM enters its stale-armed branch.
        guard waitForServiceFire(fired) else {
            fireTask.cancel()
            return XCTFail("AutoPilot did not fire while MainActor observation was held")
        }
        XCTAssertTrue(appState.isAutoPilotArmed)
        await appState.toggleAutoPilot()
        _ = try await fireTask.value
        XCTAssertTrue(appState.isTransitionRunning)
        XCTAssertTrue(appState.isTransitionBusy)
        XCTAssertFalse(appState.isAutoPilotArmed)

        let running = await service.currentSnapshot()
        let plan = try XCTUnwrap(running.activePlan)
        _ = try await service.advance(to: plan.endTimestampSeconds)
        let completed = await service.currentSnapshot()
        XCTAssertEqual(completed.state, .completed)

        // Only publication is asynchronous; the service clock and race are controlled.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while appState.isTransitionBusy, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(appState.activeTransitionState, .completed)
        XCTAssertEqual(appState.transitionProgress, 1, accuracy: 0.001)
        XCTAssertFalse(appState.isTransitionBusy)
        XCTAssertFalse(appState.isTransitionRunning)
        XCTAssertFalse(appState.isDeckAPlaying)
        XCTAssertTrue(appState.isDeckBPlaying)
        XCTAssertEqual(appState.crossfaderPosition, 1, accuracy: 0.001)
        XCTAssertNil(appState.transitionErrorMessage)

        appState.setMasterSafetyLockEnabled(false)
        appState.toggleDeckPlay(deck: .deckB)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        appState.updateCrossfader(position: 0.25)
        XCTAssertEqual(coordinator.crossfaderPosition, 0.25, accuracy: 0.001)
    }

    private func waitForServiceFire(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 5) == .success
    }

    @MainActor
    func testAutoPilotUsesCueEditsSavedAfterBothDecksLoad() async throws {
        try prepareStudio()
        let cacheURL = fixtureRoot.appendingPathComponent(PulseDeckCoreConfig.cacheFileName)
        try CachePersistence.saveAtomic(cache: try XCTUnwrap(appState.loadedCache), to: cacheURL)

        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.transitionMacroStyle = .filterEchoWash
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)

        let editor = appState.waveformEditorModel
        editor.loadTrack(try XCTUnwrap(appState.loadedCache?.tracks["deck-a.wav"]))
        editor.setCue(.mixOut, toTime: 12)
        await editor.waitForPendingSaves()
        XCTAssertEqual(appState.loadedCache?.tracks["deck-a.wav"]?.cueMarkers.mixOutCue, 12)

        editor.loadTrack(try XCTUnwrap(appState.loadedCache?.tracks["deck-b.wav"]))
        editor.setCue(.mixOut, toTime: 20)
        await editor.waitForPendingSaves()
        editor.loadTrack(try XCTUnwrap(appState.loadedCache?.tracks["deck-b.wav"]))
        editor.setCue(.vocalEntry, toTime: 18)
        await editor.waitForPendingSaves()
        editor.loadTrack(try XCTUnwrap(appState.loadedCache?.tracks["deck-b.wav"]))
        editor.setCue(.startTrim, toTime: 15)
        await editor.waitForPendingSaves()
        XCTAssertEqual(appState.loadedCache?.tracks["deck-b.wav"]?.cueMarkers.startTrimCue, 15)
        XCTAssertEqual(
            appState.autoPilotReadinessMessage,
            "Not enough music in Deck B for this mix"
        )

        editor.setCue(.startTrim, toTime: 2)
        await editor.waitForPendingSaves()
        XCTAssertNil(appState.autoPilotReadinessMessage)

        await appState.toggleAutoPilot()
        guard case .armed(_, let trigger) = appState.activeTransitionState else {
            return XCTFail("Expected AutoPilot to arm from the latest saved mix-out cue")
        }
        XCTAssertEqual(trigger, 12, accuracy: 0.001)

        let snapshot = await coordinator.transitionExecutionService.currentSnapshot()
        let request = try XCTUnwrap(snapshot.armedRequest)
        XCTAssertEqual(request.outgoingTrack.cueMarkers.mixOutCue, 12, accuracy: 0.001)
        XCTAssertEqual(request.incomingTrack.cueMarkers.startTrimCue, 2, accuracy: 0.001)
        let plan = try TransitionPlanner().plan(request)
        let incomingSeek = try XCTUnwrap(plan.events.compactMap { event -> Double? in
            if case .seek(deck: .deckB, positionSeconds: let position) = event.command { return position }
            return nil
        }.first)
        XCTAssertEqual(incomingSeek, 2, accuracy: 0.001)
    }

    @MainActor
    func testHardCutMacroDispatchesThroughAppStateAndHandsOffDeckIntent() async throws {
        try prepareStudio()
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.transitionMacroStyle = .hardCutOnDrop
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)

        XCTAssertTrue(appState.transitionIsReady)
        try await executeHardCut()

        let snapshot = await coordinator.transitionExecutionService.currentSnapshot()
        XCTAssertEqual(snapshot.activePlan?.style, .hardCutOnDrop(bars: 8, allowFallbackToFilter: false))
        XCTAssertEqual(snapshot.state, .completed)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.crossfaderPosition, 1.0, accuracy: 0.001)
        XCTAssertEqual(appState.crossfaderPosition, 1.0, accuracy: 0.001)
        XCTAssertNil(appState.transitionErrorMessage)

        XCTAssertEqual(coordinator.deckAGraph.volume, 0.0, accuracy: 0.001)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(coordinator.deckAGraph.volume, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.crossfaderPosition, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 0.0, accuracy: 0.001)
        XCTAssertFalse(coordinator.deckAGraph.isCueActive)
        XCTAssertEqual(coordinator.deckAGraph.cueFaderNode.outputVolume, 0.0)
        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertEqual(coordinator.crossfaderPosition, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 0.0, accuracy: 0.001)
        appState.updateCrossfader(position: 0.0)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckAGraph.volume, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1.0, accuracy: 0.001)
        XCTAssertEqual(coordinator.deckAGraph.masterFaderNode.outputVolume, 1.0, accuracy: 0.001)
        try assertAudibleMasterPCM()
    }

    @MainActor
    func testUpNextLoadsIntoTheDeckATransitionFreed() async throws {
        try prepareStudio(analyzedExtras: ["deck-c.wav", "deck-d.wav"])
        appState.addToUpNext("deck-d.wav")
        appState.addToUpNext("deck-d.wav")
        appState.playNext("deck-c.wav")
        XCTAssertEqual(appState.upNext, ["deck-c.wav", "deck-d.wav"], "Play Next jumps the line; duplicates are ignored")
        appState.addToUpNext("deck-b.wav")
        appState.moveUpNext(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(appState.upNext, ["deck-b.wav", "deck-c.wav", "deck-d.wav"])

        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        XCTAssertEqual(appState.upNext, ["deck-c.wav", "deck-d.wav"], "A track leaves Up Next once it loads into a deck")

        appState.transitionMacroStyle = .hardCutOnDrop
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        try await executeHardCut()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while appState.deckATrack?.relativePath != "deck-c.wav", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            await appState.waitForPendingDeckLoad(deck: .deckA)
        }

        XCTAssertEqual(appState.deckATrack?.relativePath, "deck-c.wav", "The freed outgoing deck takes the first queued track")
        XCTAssertEqual(appState.deckBTrack?.relativePath, "deck-b.wav", "The deck on air is never touched")
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(appState.upNext, ["deck-d.wav"])

        // The service keeps reporting `.completed`; later refreshes must not consume another track.
        await appState.toggleAutoPilot()
        await appState.toggleAutoPilot()
        await appState.cancelTransition()
        try await Task.sleep(for: .milliseconds(200))
        await appState.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(appState.deckATrack?.relativePath, "deck-c.wav")
        XCTAssertEqual(appState.upNext, ["deck-d.wav"])

        // A second instant transition (B out, A in) must feed the queue again.
        try await executeHardCut()
        let second = ContinuousClock.now.advanced(by: .seconds(3))
        while appState.deckBTrack?.relativePath != "deck-d.wav", ContinuousClock.now < second {
            try await Task.sleep(for: .milliseconds(20))
            await appState.waitForPendingDeckLoad(deck: .deckB)
        }
        XCTAssertNil(appState.transitionErrorMessage)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(appState.deckBTrack?.relativePath, "deck-d.wav")
        XCTAssertEqual(appState.upNext, [])
        XCTAssertEqual(appState.playLog.map(\.path), ["deck-a.wav", "deck-b.wav", "deck-c.wav"], "Played and mixed songs, in order")
    }

    @MainActor
    func testKeepMixingPlaysThroughTheQueueAndNeverRepeatsAFinishedSong() async throws {
        try prepareStudio(bpmB: 90, analyzedExtras: ["deck-c.wav"]) // 120 and 90 BPM: Bass Swap can't join them
        func wait(_ what: String, until done: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(done(), what)
        }
        let service = coordinator.transitionExecutionService
        func playTheMix() async throws {
            _ = try await service.advance(to: 10)
            let running = await service.currentSnapshot().activePlan
            _ = try await service.advance(to: try XCTUnwrap(running).endTimestampSeconds)
            try await wait("The mix ends") { !self.appState.isTransitionBusy }
        }
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.addToUpNext("deck-b.wav")
        appState.addToUpNext("deck-c.wav")
        appState.transitionMacroStyle = .beatSyncedBassSwap
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)

        await appState.toggleKeepMixing()
        try await wait("The first queued song loads and waits for the cue") { self.appState.isAutoPilotArmed }
        XCTAssertEqual(appState.deckBTrack?.relativePath, "deck-b.wav")
        XCTAssertEqual(appState.transitionMacroStyle, .beatSyncedBassSwap, "The DJ's choice stays")
        try await playTheMix()

        try await wait("The next song follows by itself") { self.appState.isAutoPilotArmed }
        XCTAssertEqual(appState.deckATrack?.relativePath, "deck-c.wav")
        XCTAssertTrue(appState.isDeckBPlaying)
        try await playTheMix()

        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertTrue(appState.keepsMixing)
        XCTAssertFalse(appState.isTransitionBusy, "The finished song is not mixed in again")
        XCTAssertEqual(appState.transitionReadinessText, "Add songs to Up Next to keep mixing")

        appState.addToUpNext("deck-b.wav")
        try await wait("A song added late is picked up") { self.appState.isAutoPilotArmed }
        await appState.toggleAutoPilot()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(appState.keepsMixing)
        XCTAssertFalse(appState.isAutoPilotArmed, "Cancelling means cancelling")
    }

    @MainActor
    func testKeepMixingStartsTheNextSongWhenNoMixWasPossible() async throws {
        try prepareStudio()
        nonisolated(unsafe) var finish: (() -> Void)?
        coordinator.deckAGraph.segmentCompletionObserverForTesting = { role, completion in
            if role == .master { finish = completion }
        }
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.addToUpNext("deck-b.wav")
        appState.toggleDeckPlay(deck: .deckA)
        appState.updateCrossfader(position: 1) // The playing deck is faded out, so no mix can start.
        await appState.toggleKeepMixing()
        let loaded = ContinuousClock.now.advanced(by: .seconds(8))
        while appState.deckBTrack == nil, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(appState.isTransitionBusy)
        XCTAssertEqual(appState.transitionReadinessText, "Move the crossfader toward the playing deck", "No false promise")

        try XCTUnwrap(finish)()
        appState.settleDecksThatPlayedToTheEnd()
        appState.settleDecksThatPlayedToTheEnd()
        XCTAssertFalse(appState.isDeckAPlaying)
        let started = ContinuousClock.now.advanced(by: .seconds(3))
        while !appState.isDeckBPlaying, ContinuousClock.now < started { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(appState.isDeckBPlaying, "The room is never left silent")

        appState.startNewSet()
        XCTAssertEqual(appState.transitionReadinessText, "Add songs to Up Next to keep mixing", "Song A ran out, so it is done")
        appState.setMasterSafetyLockEnabled(false)
        appState.toggleDeckPlay(deck: .deckB)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(appState.isDeckAPlaying || appState.isDeckBPlaying, "A pause by the DJ stays a pause")
        await appState.toggleKeepMixing()
        XCTAssertFalse(appState.keepsMixing)
    }

    @MainActor
    func testKeepMixingSurvivesAMixThatFailsToStart() async throws {
        try prepareStudio(secondsOfB: 20) // The saved analysis says 30 s, so the player refuses the mix.
        nonisolated(unsafe) var finish: (() -> Void)?
        coordinator.deckAGraph.segmentCompletionObserverForTesting = { role, completion in
            if role == .master { finish = completion }
        }
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.addToUpNext("deck-b.wav")
        appState.toggleDeckPlay(deck: .deckA)
        await appState.toggleKeepMixing()
        let failed = ContinuousClock.now.advanced(by: .seconds(8))
        while appState.transitionErrorMessage == nil, ContinuousClock.now < failed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(appState.transitionErrorMessage)
        XCTAssertTrue(appState.keepsMixing)

        try XCTUnwrap(finish)()
        appState.settleDecksThatPlayedToTheEnd()
        appState.settleDecksThatPlayedToTheEnd()
        let started = ContinuousClock.now.advanced(by: .seconds(3))
        while !appState.isDeckBPlaying, ContinuousClock.now < started { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(appState.isDeckBPlaying, "The next song starts anyway")
        await appState.toggleKeepMixing()
    }

    @MainActor
    func testAnAutomaticMixTooLongForTheSongGetsShorterInsteadOfCutting() async throws {
        try prepareStudio() // 30 s songs: only 8 bars (16 s) fit after the cue at 10 s.
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.addToUpNext("deck-b.wav")
        appState.transitionMacroStyle = .beatSyncedBassSwap
        appState.transitionPhraseBars = 32
        appState.toggleDeckPlay(deck: .deckA)
        await appState.toggleKeepMixing()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !appState.isAutoPilotArmed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard case .armed(let request, let start) = appState.activeTransitionState else { return XCTFail("Waits for its start") }
        XCTAssertEqual(request.style, .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false))
        XCTAssertEqual(start, 10, accuracy: 0.001)
        XCTAssertEqual(appState.nextMixStart(try XCTUnwrap(appState.deckATrack), playhead: 0), start, "The countdown shows the same")
        XCTAssertEqual(appState.transitionPhraseBars, 32, "The DJ's choice stays")
        await appState.toggleKeepMixing()

        appState.setMasterSafetyLockEnabled(false)
        XCTAssertTrue(appState.seekDeck(deck: .deckA, to: 11)) // The cue has passed, so the mix starts at once.
        await appState.toggleKeepMixing()
        let late = ContinuousClock.now.advanced(by: .seconds(8))
        while !appState.isTransitionRunning, ContinuousClock.now < late { try await Task.sleep(for: .milliseconds(20)) }
        let running = await coordinator.transitionExecutionService.currentSnapshot().activePlan
        XCTAssertEqual(running?.style, .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false))
        await appState.cancelTransition()
    }

    @MainActor
    func testKeepMixingLeavesAPausedSongUntilTheMixIsNear() async throws {
        try prepareStudio(analyzedExtras: ["deck-c.wav"])
        appState.setMasterSafetyLockEnabled(false)
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        appState.addToUpNext("deck-c.wav")
        appState.toggleDeckPlay(deck: .deckB)
        appState.toggleDeckPlay(deck: .deckB) // Started by mistake.
        appState.toggleDeckPlay(deck: .deckA)
        XCTAssertFalse(appState.isDeckBPlaying)
        appState.keepMixingLead = 5 // The cue is 10 s away.
        await appState.toggleKeepMixing()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(appState.deckBTrack?.relativePath, "deck-b.wav", "The DJ may still want it")

        appState.keepMixingLead = 20
        let armed = ContinuousClock.now.advanced(by: .seconds(8))
        while !appState.isAutoPilotArmed, ContinuousClock.now < armed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(appState.isAutoPilotArmed)
        XCTAssertEqual(appState.deckBTrack?.relativePath, "deck-c.wav", "Close to the cue the queue goes on")
        await appState.toggleKeepMixing()
        XCTAssertFalse(appState.isAutoPilotArmed)
    }

    @MainActor
    func testTempoReturnsToTheOriginalAfterAMixUnlessTheDJChangesIt() async throws {
        let fast = 1 + Float(50) / 512 // 9.8 %, where a mix with a wandering tempo can end
        XCTAssertEqual(AppState.allowedRate(fast - 1 / 512, from: fast), fast - 1 / 512, "One step back, not a jump to 8 %")
        XCTAssertEqual(AppState.allowedRate(fast + 1 / 512, from: fast), fast, "Never further out")
        for djTakesOver in [false, true] {
            try prepareStudio()
            for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
                appState.selectedTrackPath = path
                appState.loadSelectedTrackIntoDeck(deck: deck)
                await appState.waitForPendingDeckLoad(deck: deck)
            }
            appState.tempoReturnStep = .milliseconds(20)
            appState.nudgeDeckRate(.deckA, steps: 10)
            appState.transitionMacroStyle = .beatSyncedBassSwap
            appState.transitionPhraseBars = 8
            appState.toggleDeckPlay(deck: .deckA)
            var shown: [Float] = []
            let watch = appState.$deckBRate.sink { shown.append($0) }
            try await executeHardCut() // plays the chosen style to its end
            XCTAssertEqual(appState.activeTransitionState, .completed)
            if djTakesOver {
                XCTAssertTrue(appState.setDeckRate(1.05, deck: .deckB))
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(appState.deckRate(.deckB), 1.05, accuracy: 0.001, "The DJ's tempo stays")
            } else {
                // Setting Auto Mix holds the tempo; cancelling it lets the return go on.
                appState.selectedTrackPath = "deck-a.wav"
                appState.loadSelectedTrackIntoDeck(deck: .deckA)
                await appState.waitForPendingDeckLoad(deck: .deckA)
                await appState.toggleAutoPilot()
                XCTAssertTrue(appState.isAutoPilotArmed, appState.transitionErrorMessage ?? "")
                let held = appState.deckRate(.deckB)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(appState.deckRate(.deckB), held)
                await appState.toggleAutoPilot()
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while appState.deckRate(.deckB) != 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(coordinator.deckBGraph.timePitchParameters.rate, 1)
                let back = shown.drop { $0 < 1.015 }
                XCTAssertGreaterThan(back.count, 2, "In small steps, not one jump")
                for (before, after) in zip(back, back.dropFirst()) { XCTAssertLessThanOrEqual(abs(after - before), 1.5 / 512) }
            }
            watch.cancel()
        }
    }

    /// The offline engine's clock stands still, so the test moves the mix to its cut.
    @MainActor
    private func executeHardCut() async throws {
        await appState.executeTransition()
        let service = coordinator.transitionExecutionService
        let snapshot = await service.currentSnapshot()
        if case .inProgress = snapshot.state, let plan = snapshot.activePlan {
            _ = try await service.advance(to: plan.startTimestampSeconds + plan.durationSeconds)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while appState.activeTransitionState != .completed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Without that moment the incoming track cannot start on the downbeat and comes in late.
    @MainActor
    func testHardCutSkipsADownbeatTooCloseToPrepare() async throws {
        try prepareStudio()
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        appState.transitionMacroStyle = .hardCutOnDrop
        let bars = try XCTUnwrap(appState.deckATrack).beatGrid.barTimestamps
        XCTAssertTrue(appState.seekDeck(deck: .deckA, to: bars[2] - 0.05))
        appState.toggleDeckPlay(deck: .deckA)
        await appState.executeTransition()
        let running = await coordinator.transitionExecutionService.currentSnapshot().activePlan
        let plan = try XCTUnwrap(running, appState.transitionErrorMessage ?? "")
        XCTAssertEqual(plan.startTimestampSeconds + plan.durationSeconds, bars[3], accuracy: 0.001)
    }

    /// The player rounds every speed to 1/512, which alone would pull the tracks apart during a long mix.
    @MainActor
    func testMixHoldsTheExactTempoBetweenPlayableSteps() async throws {
        try prepareStudio(bpmB: 122)
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        appState.transitionMacroStyle = .beatSyncedBassSwap
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        await appState.executeTransition()
        XCTAssertTrue(appState.isTransitionBusy, appState.transitionErrorMessage ?? "")

        let service = coordinator.transitionExecutionService
        let start = coordinator.deckAGraph.currentMasterPlayheadSeconds()
        let target = 120.0 / 122.0
        for deck in [DeckIdentifier.deckA, .deckB] { await appState.waitForPendingLoudness(deck: deck) }
        try await Task.sleep(for: .milliseconds(150)) // The start of the mix is on screen.
        var windowRedraws = 0, progress: Set<Double> = []
        let window = appState.objectWillChange.sink { windowRedraws += 1 }
        let levels = appState.mixLevels.$progress.dropFirst().sink { progress.insert($0) }
        for step in 1...4 {
            _ = try await service.advance(to: start + Double(step) * 0.001)
            try await Task.sleep(for: .milliseconds(120))
        }
        window.cancel()
        levels.cancel()
        XCTAssertGreaterThan(progress.count, 1, "The progress bar moves")
        XCTAssertEqual(windowRedraws, 0, "without redrawing the window")

        var slip = 0.0, worst = 0.0, rates: Set<Float> = []
        for step in 1...500 { // 10 s in the driver's 20 ms ticks
            let rate = coordinator.deckBGraph.timePitchParameters.rate
            _ = try await service.advance(to: start + Double(step) * 0.02)
            slip += 0.02 * (target - Double(rate))
            worst = max(worst, abs(slip))
            rates.insert(rate)
        }
        XCTAssertLessThan(worst, 0.003, "The decks stay within 3 ms of the planned tempo")
        XCTAssertEqual(rates.count, 2, "Only the two nearest steps are used")
        XCTAssertEqual(TimePitchParameters.playableRate(1.0012), 1 + 1.0 / 512)
    }

    @MainActor
    func testManualTempoIsLimitedFollowedByTheMixAndResetByALoad() async throws {
        try prepareStudio()
        XCTAssertFalse(appState.setDeckRate(1.02, deck: .deckA), "Nothing loaded, nothing to change")
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        for _ in 0..<10 { appState.nudgeDeckRate(.deckA, steps: 1) }
        XCTAssertEqual(coordinator.deckAGraph.timePitchParameters.rate, 1 + 10.0 / 512, accuracy: 1e-6)
        XCTAssertTrue(coordinator.deckAGraph.timePitchParameters.keyLockEnabled)
        XCTAssertEqual(appState.deckRate(.deckA), 1 + 10.0 / 512, accuracy: 1e-6)
        appState.setDeckRate(2, deck: .deckB)
        XCTAssertEqual(appState.deckRate(.deckB), 1.08, accuracy: 1e-3)
        XCTAssertFalse(appState.setDeckRate(.nan, deck: .deckB))

        // Same tempo on both tracks, so the incoming deck must end up exactly as fast as the outgoing one.
        appState.transitionMacroStyle = .beatSyncedBassSwap
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        await appState.executeTransition()
        XCTAssertTrue(appState.isTransitionBusy, appState.transitionErrorMessage ?? "")
        XCTAssertTrue(appState.isTransitionRunning)
        XCTAssertEqual(appState.transitionReadinessText, "Mixing into Deck B")
        XCTAssertEqual(coordinator.deckBGraph.timePitchParameters.rate, 1.02, accuracy: 1e-3)
        XCTAssertEqual(appState.deckRate(.deckB), 1.02, accuracy: 1e-3, "The screen follows the mix")
        XCTAssertFalse(appState.setDeckRate(1, deck: .deckA), "The mix owns the tempo")
        await appState.cancelTransition()
        XCTAssertEqual(appState.deckRate(.deckB), 1.08, accuracy: 1e-3, "A cancelled mix gives the deck its tempo back")

        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        XCTAssertEqual(appState.deckRate(.deckB), 1)
        XCTAssertEqual(coordinator.deckBGraph.timePitchParameters.rate, 1)
    }

    @MainActor
    func testQueuedTrackSurvivesAMixStartedWhileItLoads() async throws {
        try prepareStudio()
        try createAudioFile(at: fixtureRoot.appendingPathComponent("deck-c.wav"), duration: 30)
        for (path, deck) in [("deck-a.wav", DeckIdentifier.deckA), ("deck-b.wav", .deckB)] {
            appState.selectedTrackPath = path
            appState.loadSelectedTrackIntoDeck(deck: deck)
            await appState.waitForPendingDeckLoad(deck: deck)
        }
        appState.addToUpNext("deck-c.wav")
        let (started, startedSignal) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        appState.beforeDeckLoadPreparationForTesting = { _ in
            startedSignal.finish()
            for await _ in release {}
        }
        appState.transitionMacroStyle = .hardCutOnDrop
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        try await executeHardCut()
        for await _ in started {} // The freed deck is now loading the queued track from a slow disk.

        appState.transitionMacroStyle = .filterEchoWash
        await appState.executeTransition()
        XCTAssertTrue(appState.isTransitionRunning)
        releaseSignal.finish()
        await appState.waitForPendingDeckLoad(deck: .deckA)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(appState.upNext, ["deck-c.wav"], "Refused because a mix runs, not because the file is bad")
        await appState.cancelTransition()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while appState.deckATrack?.relativePath != "deck-c.wav", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(appState.deckATrack?.relativePath, "deck-c.wav", "The free deck gets its track once the mix is called off")
        XCTAssertEqual(appState.upNext, [])
    }

    @MainActor
    func testUnloadableQueuedTrackIsSkippedNotStuck() async throws {
        try prepareStudio()
        try createAudioFile(at: fixtureRoot.appendingPathComponent("deck-d.wav"), duration: 30)
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.addToUpNext("gone.wav")
        appState.addToUpNext("deck-d.wav")
        appState.transitionMacroStyle = .hardCutOnDrop
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        try await executeHardCut()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while appState.upNext.first == "gone.wav", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(appState.upNext, ["deck-d.wav"], "A missing file leaves the queue instead of blocking it")
        XCTAssertEqual(appState.deckATrack?.relativePath, "deck-a.wav")
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
    }

    @MainActor
    func testCancelledTransitionLeavesUpNextAlone() async throws {
        try prepareStudio()
        try createAudioFile(at: fixtureRoot.appendingPathComponent("deck-c.wav"), duration: 30)
        appState.selectedTrackPath = "deck-a.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckA)
        await appState.waitForPendingDeckLoad(deck: .deckA)
        appState.selectedTrackPath = "deck-b.wav"
        appState.loadSelectedTrackIntoDeck(deck: .deckB)
        await appState.waitForPendingDeckLoad(deck: .deckB)
        appState.addToUpNext("deck-c.wav")
        appState.transitionMacroStyle = .filterEchoWash
        appState.transitionPhraseBars = 8
        appState.toggleDeckPlay(deck: .deckA)
        await appState.executeTransition()
        XCTAssertTrue(appState.isTransitionRunning)
        await appState.cancelTransition()
        try await Task.sleep(for: .milliseconds(200))
        await appState.waitForPendingDeckLoad(deck: .deckA)
        XCTAssertEqual(appState.deckATrack?.relativePath, "deck-a.wav", "A cancelled transition hands the deck back, not to the queue")
        XCTAssertEqual(appState.upNext, ["deck-c.wav"])
    }

    @MainActor
    private func assertAudibleMasterPCM(file: StaticString = #filePath, line: UInt = #line) throws {
        try assertAudiblePCM(coordinator.masterAudioEngine.rawEngine, file: file, line: line)
    }

    private func assertAudiblePCM(_ engine: AVAudioEngine, file: StaticString = #filePath, line: UInt = #line) throws {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        var peak: Float = 0
        // Render beyond the time-pitch pipeline's startup latency before checking signal.
        for _ in 0..<8 {
            XCTAssertEqual(try engine.renderOffline(4096, to: buffer), .success, file: file, line: line)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<Int(buffer.frameLength) {
                peak = max(peak, abs(channels[0][frame]))
            }
        }
        XCTAssertGreaterThan(peak, 0.05, "Manual playback must produce actual PCM after transition recovery", file: file, line: line)
    }

    private func createAudioFile(at url: URL, duration: Double) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(frames) {
            let sample = Float(sin(Double(frame) * 0.05) * 0.2)
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        try file.write(from: buffer)
    }

    private func makeEntry(path: String, startTrimCue: Double = 0, bpm: Double = 120) throws -> TrackCacheEntry {
        let duration = 30.0
        let interval = 60 / bpm
        let timestamps = stride(from: 0.0, to: duration, by: interval).map { $0 }
        let peaks = [Float](repeating: 0.2, count: 64)
        return TrackCacheEntry(
            relativePath: path,
            fileFingerprint: try LibraryTrackSource.fingerprint(at: fixtureRoot.appendingPathComponent(path)),
            fileSizeBytes: 1_000,
            fileModificationTime: "2026-10-23T00:00:00Z",
            duration: duration,
            sampleRate: 44100,
            channels: 2,
            bitDepth: 16,
            bpm: bpm,
            musicalKey: "8A",
            confidence: 0.95,
            waveformMetadata: WaveformMetadata(
                sampleCount: peaks.count,
                downsampleFactor: 512,
                peakValues: peaks,
                lowBandPeaks: peaks,
                midBandPeaks: peaks,
                highBandPeaks: peaks
            ),
            beatGrid: BeatGrid(
                firstBeatOffsetSeconds: 0,
                beatIntervalSeconds: interval,
                beatTimestamps: timestamps
            ),
            structure: TrackStructure(sections: [], vocalSegments: []),
            cueMarkers: CueMarkers(
                startTrimCue: startTrimCue,
                vocalEntryCue: 4,
                mixOutCue: 10,
                endTrimCue: duration
            ),
            analyzerVersion: "offline-test",
            analysisTimestamp: "2026-10-23T00:00:00Z"
        )
    }
}
