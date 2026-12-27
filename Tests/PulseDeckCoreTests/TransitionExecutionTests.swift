import XCTest
import AVFoundation
import CoreAudio
@testable import PulseDeckCore
@testable import PulseDeckAI

final class TransitionExecutionTests: XCTestCase {

    private func createTestWavFile(durationSeconds: Double = 30.0) throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("test_trans_\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100.0, channels: 2)!
        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
        let frameCount = AVAudioFrameCount(44100.0 * durationSeconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        // Populate non-zero samples to verify render pipeline
        if let channelData = buffer.floatChannelData {
            for i in 0..<Int(frameCount) {
                let sample = sin(Float(i) * 0.05) * 0.5
                channelData[0][i] = sample
                channelData[1][i] = sample
            }
        }
        try file.write(from: buffer)
        return fileURL
    }

    private func makeDescriptor(
        deck: DeckIdentifier,
        duration: Double,
        bpm: Double,
        mixOutCue: Double,
        startTrimCue: Double = 0.0,
        endTrimCue: Double? = nil
    ) -> TrackTransitionDescriptor {
        let end = endTrimCue ?? duration
        let beatInterval = 60.0 / bpm
        var timestamps: [Double] = []
        var t = 0.0
        while t <= duration {
            timestamps.append(t)
            t += beatInterval
        }
        let grid = BeatGrid(firstBeatOffsetSeconds: 0.0, beatIntervalSeconds: beatInterval, beatTimestamps: timestamps)
        let vCue = startTrimCue + (mixOutCue - startTrimCue) * 0.5
        let markers = CueMarkers(
            startTrimCue: startTrimCue,
            vocalEntryCue: vCue,
            mixOutCue: mixOutCue,
            endTrimCue: end
        )
        return TrackTransitionDescriptor(
            deck: deck,
            duration: duration,
            bpm: bpm,
            confidence: 0.95,
            cueMarkers: markers,
            beatGrid: grid
        )
    }

    private func render(_ engine: AVAudioEngine, frames: AVAudioFrameCount = 4096) throws {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: frames
        ))
        XCTAssertEqual(try engine.renderOffline(frames, to: buffer), .success)
    }

    // MARK: - 1. Command Execution & FX Mapping

    func testCommandExecutionAppliesAllCommandsToDecks() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 10.0)
        let descB = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false),
            triggerPositionSeconds: 10.0
        )

        let plan = try await service.startTransition(request: request)
        XCTAssertEqual(plan.outgoingDeck, .deckA)
        XCTAssertEqual(plan.incomingDeck, .deckB)

        let snapshot = await service.snapshot
        XCTAssertEqual(snapshot.outgoingDeck, .deckA)
        XCTAssertEqual(snapshot.incomingDeck, .deckB)
        if case .inProgress(let style, _) = snapshot.state {
            XCTAssertEqual(style, request.style)
        } else {
            XCTFail("Expected state to be .inProgress")
        }

        // Advance to midpoint downbeat (bass swap offset)
        let midpointTime = plan.startTimestampSeconds + (plan.metadata.bassSwapOffsetSeconds ?? 8.0)
        let midCommands = try await service.advance(to: midpointTime)
        XCTAssertFalse(midCommands.isEmpty)

        // Verify EQ cut on Deck A and restoration on Deck B
        XCTAssertEqual(coordinator.deckAGraph.masterEQNode.bands[0].gain, -24.0)
        XCTAssertEqual(coordinator.deckBGraph.masterEQNode.bands[0].gain, 0.0)

        // Advance to end of transition
        let endCommands = try await service.advance(to: plan.endTimestampSeconds)
        XCTAssertFalse(endCommands.isEmpty)

        let endSnapshot = await service.snapshot
        XCTAssertEqual(endSnapshot.state, .completed)
        XCTAssertEqual(endSnapshot.progress, 1.0)
        XCTAssertEqual(coordinator.deckAGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0)
    }

    func testAutomationNeverLiftsAnEQBandTheDJHadCut() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }
        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()
        // The DJ has the outgoing bass killed and the mids slightly cut.
        coordinator.deckAGraph.eqParameters = EQ3BandParameters(lowGainDB: -24, midGainDB: -3, highGainDB: 0)
        let request = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 10.0),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0),
            style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false),
            triggerPositionSeconds: 10.0)
        let plan = try await service.startTransition(request: request)
        XCTAssertEqual(coordinator.deckAGraph.eqParameters.lowGainDB, -24, "No bass slam when the mix starts")
        XCTAssertEqual(coordinator.deckAGraph.eqParameters.midGainDB, -3)
        _ = try await service.advance(to: plan.startTimestampSeconds + 2.0) // bar 1, pre-swap
        XCTAssertEqual(coordinator.deckAGraph.eqParameters.lowGainDB, -24)
        XCTAssertLessThanOrEqual(coordinator.deckAGraph.eqParameters.midGainDB, -3)
        XCTAssertEqual(coordinator.deckBGraph.eqParameters.lowGainDB, -24, "The incoming deck still follows the plan")
        _ = await service.cancelTransition()
        XCTAssertEqual(coordinator.deckAGraph.eqParameters.lowGainDB, -24, "Cancel (the panic path) must not slam the bass back")
    }

    func testLaterTempoStepsKeepFollowingAPitchTheDJMoved() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }
        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()
        // The incoming drummer slows from 0.50 s to 0.51 s per beat after 16 beats.
        var beats = [0.0]
        for index in 0..<55 { beats.append(beats[index] + (index < 16 ? 0.5 : 0.51)) }
        let incoming = TrackTransitionDescriptor(
            deck: .deckB, duration: 30, bpm: 120, confidence: 0.95,
            cueMarkers: CueMarkers(startTrimCue: 0, vocalEntryCue: 2, mixOutCue: 25, endTrimCue: 30),
            beatGrid: BeatGrid(firstBeatOffsetSeconds: 0, beatIntervalSeconds: 0.505, beatTimestamps: beats))
        let plan = try await service.startTransition(request: TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 10.0), incomingTrack: incoming,
            style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false), triggerPositionSeconds: 10.0))
        var steps: [(offset: Double, rate: Float)] = []
        for event in plan.events {
            if case .setRate(.deckB, let rate, _) = event.command { steps.append((event.timeOffsetSeconds, rate)) }
        }
        XCTAssertEqual(steps.count, 4)
        let last = try XCTUnwrap(steps.last)
        XCTAssertGreaterThan(last.rate, steps[0].rate + 0.01)
        coordinator.deckAGraph.timePitchParameters.rate = TimePitchParameters.playableRate(1.02)
        _ = try await service.advance(to: plan.startTimestampSeconds + 1)
        _ = try await service.advance(to: plan.startTimestampSeconds + last.offset + 0.02)
        XCTAssertEqual(coordinator.deckBGraph.timePitchParameters.rate, last.rate * coordinator.deckAGraph.timePitchParameters.rate, accuracy: 0.002)
        _ = await service.cancelTransition()
    }

    @MainActor
    func testManualEQIsRefusedOnceAutomationStartsEvenBeforeTheUISeesIt() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }
        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()
        let root = FileManager.default.temporaryDirectory
        let app = AppState(libraryRootURL: root, waveformEditorModel: WaveformEditorModel(libraryRootURL: root),
                           audioCoordinator: coordinator, startCoordinator: false)
        XCTAssertTrue(app.setDeckEQ(deck: .deckA, eq: EQ3BandParameters(lowGainDB: -6)))
        let request = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 10.0),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0),
            style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false),
            triggerPositionSeconds: 10.0)
        _ = try await service.startTransition(request: request) // AppState has not polled the service yet.
        XCTAssertFalse(app.isEQAutomated, "Precondition: the UI still believes nothing is running")
        let automated = coordinator.deckAGraph.eqParameters
        XCTAssertFalse(app.setDeckEQ(deck: .deckA, eq: EQ3BandParameters(lowGainDB: 6, midGainDB: 6, highGainDB: 6)))
        XCTAssertEqual(coordinator.deckAGraph.eqParameters, automated, "Automation keeps the EQ")
        _ = await service.cancelTransition()
        XCTAssertTrue(app.setDeckEQ(deck: .deckA, eq: EQ3BandParameters(lowGainDB: -3)), "Manual EQ is back after cancel")
    }

    // MARK: - 2. Filter Echo Wash & Initial Gains

    func testFilterEchoWashAppliesInitialMuteBeforePlayAndEchoEffect() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 18.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 6.0, echoSend: 0.6),
            triggerPositionSeconds: 5.0
        )

        _ = try await service.startTransition(request: request)
        _ = try await service.advance(to: 5.0)

        // Initial gain preparation: incoming deck B must be muted at 0.0
        XCTAssertEqual(coordinator.deckBGraph.volume, 0.0)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)

        // The echo starts dry (no jump in the dry level) and reaches the full send after a quarter (1.5 s).
        XCTAssertTrue(coordinator.deckAGraph.masterEchoNode.bypass)

        // Advance halfway: equal-power S-curve volume and filter sweep
        let midCommands = try await service.advance(to: 8.0)
        XCTAssertFalse(midCommands.isEmpty)
        XCTAssertFalse(coordinator.deckAGraph.masterEchoNode.bypass)
        XCTAssertEqual(coordinator.deckAGraph.masterEchoNode.wetDryMix, 60.0, accuracy: 0.01)
        XCTAssertEqual(coordinator.deckAGraph.masterEchoNode.feedback, 50.0, accuracy: 0.01)
        XCTAssertFalse(coordinator.deckAGraph.masterFilterNode.bypass)
        XCTAssertGreaterThan(coordinator.deckAGraph.masterFilterNode.bands[0].frequency, 20.0)
        XCTAssertGreaterThan(coordinator.deckBGraph.volume, 0.0)
        XCTAssertLessThan(coordinator.deckAGraph.volume, 1.0)

        // Advance to completion
        _ = try await service.advance(to: 11.0)
        XCTAssertEqual(coordinator.deckAGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0)
        XCTAssertTrue(coordinator.deckAGraph.masterEchoNode.bypass)
    }

    // MARK: - 3. Hard Cut on Drop

    func testHardCutOnDropDownbeatInstantSwitch() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 16.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .hardCutOnDrop(bars: 1, allowFallbackToFilter: false),
            triggerPositionSeconds: 3.5
        )

        let plan = try await service.startTransition(request: request)
        XCTAssertEqual(plan.startTimestampSeconds, 3.5)
        XCTAssertEqual(plan.endTimestampSeconds, 4.0)

        // At trigger position (3.5s), deck B is pre-cued and muted
        XCTAssertEqual(coordinator.deckBGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.volume, 1.0)

        // Advance to cut time (4.0s)
        let cutCommands = try await service.advance(to: plan.endTimestampSeconds)
        XCTAssertFalse(cutCommands.isEmpty)

        // Deck A cut to 0.0, Deck B at 1.0
        XCTAssertEqual(coordinator.deckAGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
    }

    // MARK: - 4. Deterministic Clock Harness & Skipped Updates

    func testSkippedUpdatesEmitAllIntermediateEventsInOrder() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 2.0)
        let descB = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false),
            triggerPositionSeconds: 2.0
        )

        let plan = try await service.startTransition(request: request)

        // Direct leap from start (2.0s) straight to end (18.0s), skipping all intermediate bars
        let batch = try await service.advance(to: plan.endTimestampSeconds)
        XCTAssertGreaterThan(batch.count, 10)

        let snap = await service.snapshot
        XCTAssertEqual(snap.state, .completed)
        XCTAssertEqual(snap.remainingEventCount, 0)
        XCTAssertEqual(coordinator.deckAGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0)
    }

    // MARK: - 5. Backend AutoPilot One-Shot Trigger

    func testAutoPilotArmsAndFiresOnceAtMixOutCue() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 10.0)
        let descB = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 4.0, echoSend: 0.5),
            triggerPositionSeconds: 10.0
        )

        let plan = try await service.armAutoPilot(request: request)
        XCTAssertEqual(plan.startTimestampSeconds, 10.0)

        let snapBefore = await service.snapshot
        XCTAssertTrue(snapBefore.isAutoPilotArmed)
        if case .armed(let armedReq, let trigger) = snapBefore.state {
            XCTAssertEqual(armedReq, request)
            XCTAssertEqual(trigger, 10.0)
        } else {
            XCTFail("Expected .armed state")
        }

        // Tick before trigger position (e.g. at 5.0s) -> AutoPilot does not fire
        let preCommands = try await service.tick(playheadSeconds: 5.0)
        XCTAssertTrue(preCommands.isEmpty)
        let snapPre = await service.snapshot
        XCTAssertTrue(snapPre.isAutoPilotArmed)

        // Tick at trigger position (10.0s) -> Fires ONCE!
        let fireCommands = try await service.tick(playheadSeconds: 10.0)
        XCTAssertTrue(fireCommands.isEmpty) // Live deck remains at 0s despite the forced trigger tick.

        let snapFired = await service.snapshot
        XCTAssertFalse(snapFired.isAutoPilotArmed)
        if case .inProgress = snapFired.state {
            // Success
        } else {
            XCTFail("Expected state to transition to .inProgress after trigger")
        }

        let startCommands = try await service.advance(to: 10.0)
        XCTAssertFalse(startCommands.isEmpty)

        // Additional ticks on same generation do not re-trigger or restart
        let subsequentCommands = try await service.tick(playheadSeconds: 10.5)
        XCTAssertFalse(subsequentCommands.isEmpty) // Emits intermediate wash steps, not a restart
    }

    func testAutoPilotDisarmRemovesPendingTrigger() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 10.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 18.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 4.0),
            triggerPositionSeconds: 10.0
        )

        try await service.armAutoPilot(request: request)
        let isArmed = await service.snapshot.isAutoPilotArmed
        XCTAssertTrue(isArmed)

        await service.disableAutoPilot()
        let snap = await service.snapshot
        XCTAssertFalse(snap.isAutoPilotArmed)
        XCTAssertEqual(snap.state, .idle)

        // Ticking past 10.0s does nothing when disarmed
        let commands = try await service.tick(playheadSeconds: 10.5)
        XCTAssertTrue(commands.isEmpty)
    }

    // MARK: - 6. Safe Cancellation & Emergency DSP Recovery

    func testCancellationRestoresIncomingRateAndKeyLock() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }
        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        let original = TimePitchParameters(rate: 1.0, pitchCents: 0, keyLockEnabled: false)
        coordinator.deckBGraph.timePitchParameters = original
        coordinator.deckAGraph.play()
        let request = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 5.0),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 30.0, bpm: 126.0, mixOutCue: 25.0),
            style: .filterEchoWash(durationSeconds: 8.0, echoSend: 0.8),
            triggerPositionSeconds: 5.0
        )
        _ = try await service.startTransition(request: request)
        _ = try await service.advance(to: 9.0)
        XCTAssertNotEqual(coordinator.deckBGraph.timePitchParameters, original, "Plan must retune incoming")

        _ = await service.cancelTransition()

        XCTAssertEqual(coordinator.deckBGraph.timePitchParameters, original)
    }

    func testCancellationGivesTheOutgoingDeckItsOwnEQBack() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let url = try createTestWavFile(durationSeconds: 30.0)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        let djEQ = EQ3BandParameters(lowGainDB: 4, midGainDB: -3, highGainDB: 2)
        coordinator.deckAGraph.eqParameters = djEQ
        coordinator.deckAGraph.play()
        _ = try await service.startTransition(request: TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 30, bpm: 120, mixOutCue: 5),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 30, bpm: 120, mixOutCue: 25),
            style: .filterEchoWash(durationSeconds: 8), triggerPositionSeconds: 5))
        _ = try await service.advance(to: 9)
        _ = await service.cancelTransition()
        XCTAssertEqual(coordinator.deckAGraph.eqParameters, djEQ, "Boosts included, not reset to flat")
    }

    func testCancellationRestoresOutgoingUnityVolumeAndClearsFX() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 8.0, echoSend: 0.8),
            triggerPositionSeconds: 5.0
        )

        _ = try await service.startTransition(request: request)

        // Advance to mid-wash where outgoing deck is filtered, echoed, and faded down
        _ = try await service.advance(to: 9.0)
        XCTAssertLessThan(coordinator.deckAGraph.volume, 1.0)
        XCTAssertGreaterThan(coordinator.deckBGraph.volume, 0.0)
        XCTAssertFalse(coordinator.deckAGraph.masterEchoNode.bypass)

        // Trigger immediate cancellation
        let recoveryCommands = await service.cancelTransition()
        XCTAssertFalse(recoveryCommands.isEmpty)

        let snap = await service.snapshot
        XCTAssertEqual(snap.state, .cancelled)

        // Outgoing deck A restored
        XCTAssertEqual(coordinator.deckAGraph.volume, 1.0)
        XCTAssertEqual(coordinator.deckAGraph.eqParameters.lowGainDB, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.filterParameters.sweep, 0.0)
        XCTAssertTrue(coordinator.deckAGraph.masterEchoNode.bypass)

        // Incoming deck B safely muted and stopped
        XCTAssertEqual(coordinator.deckBGraph.volume, 0.0)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertTrue(coordinator.deckBGraph.masterEchoNode.bypass)
    }

    // MARK: - 7. Pause & Playback Recovery Without Accidental Restart

    func testPauseDuringTransitionPreventsAccidentalRestart() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 15.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 6.0),
            triggerPositionSeconds: 5.0
        )

        _ = try await service.startTransition(request: request)

        // Pause deck A
        coordinator.deckAGraph.pause()
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)

        // Ticking while paused must not emit commands or call play()
        let pausedCommands = try await service.tick()
        XCTAssertTrue(pausedCommands.isEmpty)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)
    }

    // MARK: - 8. Generation / Rate / Track Invalidation

    func testRateChangeDuringTransitionInvalidatesAndCancelsPlan() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 25.0)
        let urlB = try createTestWavFile(durationSeconds: 25.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 25.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 25.0, bpm: 120.0, mixOutCue: 20.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 6.0),
            triggerPositionSeconds: 5.0
        )

        _ = try await service.startTransition(request: request)

        // User or tempo fader changes playback rate on Deck A
        coordinator.deckAGraph.timePitchParameters = TimePitchParameters(rate: 1.08)

        // Next tick must detect rate mismatch, cancel transition and restore unity
        let recovery = try await service.tick(playheadSeconds: 6.0)
        XCTAssertFalse(recovery.isEmpty)

        let snap = await service.snapshot
        XCTAssertEqual(snap.state, .cancelled)
        XCTAssertEqual(coordinator.deckAGraph.volume, 1.0)
    }

    func testTrackReloadDuringTransitionInvalidatesAndCancelsPlan() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA1 = try createTestWavFile(durationSeconds: 25.0)
        let urlA2 = try createTestWavFile(durationSeconds: 25.0)
        let urlB = try createTestWavFile(durationSeconds: 25.0)
        defer {
            try? FileManager.default.removeItem(at: urlA1)
            try? FileManager.default.removeItem(at: urlA2)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA1)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 25.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 25.0, bpm: 120.0, mixOutCue: 20.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 6.0),
            triggerPositionSeconds: 5.0
        )

        _ = try await service.startTransition(request: request)

        // Deck A reloads another track during transition
        try coordinator.deckAGraph.loadTrack(url: urlA2)

        // Tick detects schedule generation change and cancels transition
        let recovery = try await service.tick(playheadSeconds: 6.0)
        XCTAssertFalse(recovery.isEmpty)
        let finalSnap = await service.snapshot
        XCTAssertEqual(finalSnap.state, .cancelled)
    }

    // MARK: - 9. Loaded Track & Identity Validation

    func testStartTransitionRejectsUnloadedOrMismatchedDecks() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let descA = makeDescriptor(deck: .deckA, duration: 15.0, bpm: 120.0, mixOutCue: 5.0)
        let descB = makeDescriptor(deck: .deckB, duration: 15.0, bpm: 120.0, mixOutCue: 12.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 4.0),
            triggerPositionSeconds: 5.0
        )

        // Deck A and B have no tracks loaded yet
        do {
            _ = try await service.startTransition(request: request)
            XCTFail("Expected trackNotLoaded error")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .trackNotLoaded(.deckA))
        }

        // Load track on Deck A with different duration (25.0s vs 15.0s)
        let url = try createTestWavFile(durationSeconds: 25.0)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)

        do {
            _ = try await service.startTransition(request: request)
            XCTFail("Expected trackMismatch error")
        } catch let error as TransitionExecutionServiceError {
            if case .trackMismatch(let deck, let expected, _) = error {
                XCTAssertEqual(deck, .deckA)
                XCTAssertEqual(expected, 15.0)
            } else {
                XCTFail("Expected .trackMismatch error")
            }
        }
    }

    // MARK: - 10. Real Offline AV Graph Render Smoke

    func testRealOfflineAVGraphRenderSmokeDuringTransition() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let master = coordinator.masterAudioEngine.rawEngine
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100.0, channels: 2))
        try master.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try coordinator.start()
        defer { coordinator.stop() }

        let urlA = try createTestWavFile(durationSeconds: 10.0)
        let urlB = try createTestWavFile(durationSeconds: 10.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 10.0, bpm: 120.0, mixOutCue: 1.0)
        let descB = makeDescriptor(deck: .deckB, duration: 10.0, bpm: 120.0, mixOutCue: 8.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 2.0, echoSend: 0.5),
            triggerPositionSeconds: 1.0
        )

        _ = try await service.startTransition(request: request)

        // Render frames offline through the AV graph
        for _ in 0..<15 {
            try render(master, frames: 4096)
        }

        let playhead = coordinator.deckAGraph.masterPlayheadSeconds
        XCTAssertGreaterThan(playhead, 0.0)

        // Advance transition with live playhead
        let commands = try await service.advance(to: 2.0)
        XCTAssertFalse(commands.isEmpty)

        // Render more frames to smoke-test echo delay and filter units in action
        for _ in 0..<15 {
            try render(master, frames: 4096)
        }

        _ = try await service.advance(to: 3.1)
        let endSmokeSnap = await service.snapshot
        XCTAssertEqual(endSmokeSnap.state, .completed)
        XCTAssertEqual(coordinator.deckAGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0)
    }

    // MARK: - 13. Future-Start Live Playhead Progression (P1 L251 Regression)

    func testFutureStartPlayheadAdvancesMonotonicallyWithoutRegressionError() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        // 120 BPM: beat interval = 0.5s. Downbeats at 0.0, 2.0, 4.0, 6.0, 8.0...
        // Non-downbeat trigger at 3.5s quantizes start to 4.0s!
        let descA = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 3.5)
        let descB = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false),
            triggerPositionSeconds: 3.5
        )

        let plan = try await service.startTransition(request: request)
        XCTAssertEqual(plan.startTimestampSeconds, 4.0)

        // 1. Initial start at 3.5s: commands must be empty, incoming deck NOT playing yet
        let snapStart = await service.snapshot
        XCTAssertEqual(snapStart.state, .inProgress(style: request.style, progress: 0.0))
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)

        let earlyTick = try await service.advance(to: 0.02)
        XCTAssertTrue(earlyTick.isEmpty)

        // 2. Live tick at 3.52s: must not throw timeRegressed, commands empty, deck B not playing
        let tick1 = try await service.advance(to: 3.52)
        XCTAssertTrue(tick1.isEmpty)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)

        // 3. Live tick at 3.99s (strictly before 4.0s downbeat): commands still empty, deck B not playing
        let tick2 = try await service.advance(to: 3.99)
        XCTAssertTrue(tick2.isEmpty)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)

        // 4. Live tick at 4.0s downbeat: start commands emitted and executed!
        let startCommands = try await service.advance(to: 4.0)
        XCTAssertFalse(startCommands.isEmpty)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)

        // 5. Monotonic progression to completion
        _ = try await service.advance(to: plan.endTimestampSeconds)
        let snapEnd = await service.snapshot
        XCTAssertEqual(snapEnd.state, .completed)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)
    }

    // MARK: - 14. AutoPilot Deck-Scoped One-Shot History (P2 L376 Regression)

    func testAutoPilotDeckScopedOneShotHistoryPermitsConsecutiveTransitions() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 30.0)
        let urlB = try createTestWavFile(durationSeconds: 30.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        // Seek both decks to force identical numeric scheduleGeneration (e.g. 4)
        for _ in 0..<3 {
            coordinator.deckAGraph.seek(to: 0.0)
            coordinator.deckBGraph.seek(to: 0.0)
        }
        let genA = coordinator.deckAGraph.scheduleGeneration
        let genB = coordinator.deckBGraph.scheduleGeneration
        XCTAssertEqual(genA, genB)
        XCTAssertGreaterThan(genA, 0)

        // One extra A seek makes A's firing generation equal B's generation after incoming pre-cue.
        coordinator.deckAGraph.seek(to: 0)
        let firedGenerationA = coordinator.deckAGraph.scheduleGeneration

        // Phase 1: AutoPilot on Deck A (A -> B)
        let descA1 = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 10.0)
        let descB1 = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let requestAtoB = TransitionRequest(
            outgoingTrack: descA1,
            incomingTrack: descB1,
            style: .filterEchoWash(durationSeconds: 2.0, echoSend: 0.5),
            triggerPositionSeconds: 10.0
        )

        try await service.armAutoPilot(request: requestAtoB)
        let fireA = try await service.tick(playheadSeconds: 10.0)
        XCTAssertTrue(fireA.isEmpty)
        let startA = try await service.advance(to: 10)
        XCTAssertFalse(startA.isEmpty)

        let snapA = await service.snapshot
        if case .inProgress = snapA.state {
            // Fired successfully
        } else {
            XCTFail("Expected transition in progress")
        }

        // Complete A -> B
        _ = try await service.advance(to: 12.1)
        let snapAEnd = await service.snapshot
        XCTAssertEqual(snapAEnd.state, .completed)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, firedGenerationA)

        // Phase 2: Consecutive AutoPilot on Deck B (B -> A) with the EXACT same numeric generation
        coordinator.deckBGraph.play()
        let descB2 = makeDescriptor(deck: .deckB, duration: 30.0, bpm: 120.0, mixOutCue: 10.0)
        let descA2 = makeDescriptor(deck: .deckA, duration: 30.0, bpm: 120.0, mixOutCue: 25.0)

        let requestBtoA = TransitionRequest(
            outgoingTrack: descB2,
            incomingTrack: descA2,
            style: .filterEchoWash(durationSeconds: 2.0, echoSend: 0.5),
            triggerPositionSeconds: 10.0
        )

        try await service.armAutoPilot(request: requestBtoA)

        // Must fire ONCE because identity is (DeckIdentifier, generation), NOT generation alone!
        let fireB = try await service.tick(playheadSeconds: 10.0)
        XCTAssertTrue(fireB.isEmpty)
        let startB = try await service.advance(to: 10)
        XCTAssertFalse(startB.isEmpty)

        let snapB = await service.snapshot
        if case .inProgress = snapB.state {
            // Fired successfully despite identical numeric generation!
        } else {
            XCTFail("Expected Deck B AutoPilot to fire, not be suppressed by Deck A history")
        }

        // Same deck at same generation cannot refire
        let reFireB = try await service.tick(playheadSeconds: 10.0)
        XCTAssertTrue(reFireB.isEmpty)
    }

    // MARK: - 15. Crossfader Endpoint Integration & Effective Gains (P1 L442 Regression)

    func testCrossfaderEndpointsIntegrationAndEffectiveGains() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 2.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 18.0)

        // Case 1: Initial Crossfader at Endpoint 0.0 (full Deck A)
        coordinator.setCrossfader(position: 0.0)
        XCTAssertEqual(coordinator.deckAGraph.crossfaderWeight, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.crossfaderWeight, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 0.0)

        let requestAtoB = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 2.0, echoSend: 0.5),
            triggerPositionSeconds: 2.0
        )

        _ = try await service.startTransition(request: requestAtoB)

        // At start: Deck A remains at effective gain 1.0 (no spike, no drop), Deck B muted at 0.0
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.crossfaderWeight, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.crossfaderWeight, 1.0)

        // Live execution at midpoint
        _ = try await service.advance(to: 3.0)
        XCTAssertGreaterThan(coordinator.deckAGraph.effectiveMasterGain, 0.0)
        XCTAssertGreaterThan(coordinator.deckBGraph.effectiveMasterGain, 0.0)

        // Completion: Crossfader explicitly handed to Deck B (1.0)
        _ = try await service.advance(to: 4.1)
        let snapEnd1 = await service.snapshot
        XCTAssertEqual(snapEnd1.state, .completed)
        XCTAssertEqual(coordinator.crossfaderPosition, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.crossfaderWeight, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.volume, 1.0)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1.0) // Audible incoming at finish!
        XCTAssertEqual(coordinator.deckAGraph.crossfaderWeight, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 0.0)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)

        // Case 2: Transition B -> A from Endpoint 1.0 (full Deck B)
        coordinator.deckBGraph.play()
        let descB2 = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 2.0)
        let descA2 = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 18.0)

        let requestBtoA = TransitionRequest(
            outgoingTrack: descB2,
            incomingTrack: descA2,
            style: .filterEchoWash(durationSeconds: 2.0, echoSend: 0.5),
            triggerPositionSeconds: 2.0
        )

        _ = try await service.startTransition(request: requestBtoA)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1.0)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 0.0)

        _ = try await service.advance(to: 4.1)
        let snapEnd2 = await service.snapshot
        XCTAssertEqual(snapEnd2.state, .completed)
        XCTAssertEqual(coordinator.crossfaderPosition, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.crossfaderWeight, 1.0)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1.0) // Audible incoming at finish!
        XCTAssertEqual(coordinator.deckBGraph.crossfaderWeight, 0.0)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
    }

    // MARK: - 16. Crossfader Restoration on Cancellation

    func testCrossfaderRestorationOnCancellation() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        coordinator.setCrossfader(position: 0.0)

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 2.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 18.0)

        let request = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 4.0, echoSend: 0.5),
            triggerPositionSeconds: 2.0
        )

        _ = try await service.startTransition(request: request)
        _ = try await service.advance(to: 3.0)

        // Cancel transition mid-way
        let recoveryCommands = await service.cancelTransition()
        XCTAssertFalse(recoveryCommands.isEmpty)

        // Verify pre-transition crossfader position and unity outgoing gains restored
        XCTAssertEqual(coordinator.crossfaderPosition, 0.0)
        XCTAssertEqual(coordinator.deckAGraph.crossfaderWeight, 1.0)
        XCTAssertEqual(coordinator.deckAGraph.volume, 1.0)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1.0)

        XCTAssertEqual(coordinator.deckBGraph.volume, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.crossfaderWeight, 0.0)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 0.0)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
    }

    // MARK: - 17. Incompatible Crossfader Routing Rejected

    func testCrossfaderIncompatibleRoutingRejected() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService

        let urlA = try createTestWavFile(durationSeconds: 20.0)
        let urlB = try createTestWavFile(durationSeconds: 20.0)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        try coordinator.deckAGraph.loadTrack(url: urlA)
        try coordinator.deckBGraph.loadTrack(url: urlB)
        coordinator.deckAGraph.play()

        let descA = makeDescriptor(deck: .deckA, duration: 20.0, bpm: 120.0, mixOutCue: 2.0)
        let descB = makeDescriptor(deck: .deckB, duration: 20.0, bpm: 120.0, mixOutCue: 18.0)

        // Crossfader at 1.0 means Deck A is muted on master (weight = 0.0)
        coordinator.setCrossfader(position: 1.0)

        let requestAtoB = TransitionRequest(
            outgoingTrack: descA,
            incomingTrack: descB,
            style: .filterEchoWash(durationSeconds: 2.0, echoSend: 0.5),
            triggerPositionSeconds: 2.0
        )

        do {
            _ = try await service.startTransition(request: requestAtoB)
            XCTFail("Expected incompatibleCrossfaderRouting error")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .incompatibleCrossfaderRouting(deck: .deckA, crossfaderPosition: 1.0))
        }
    }

    func testExplicitFutureTriggersWaitForActualPlayhead() async throws {
        for style: TransitionStyle in [
            .filterEchoWash(durationSeconds: 2.0),
            .hardCutOnDrop(bars: 1, allowFallbackToFilter: false),
            .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false)
        ] {
            let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
            let service = coordinator.transitionExecutionService
            let url = try createTestWavFile()
            defer { try? FileManager.default.removeItem(at: url) }
            try coordinator.deckAGraph.loadTrack(url: url)
            try coordinator.deckBGraph.loadTrack(url: url)
            coordinator.deckAGraph.play()
            let request = TransitionRequest(
                outgoingTrack: makeDescriptor(deck: .deckA, duration: 30, bpm: 120, mixOutCue: 10),
                incomingTrack: makeDescriptor(deck: .deckB, duration: 30, bpm: 120, mixOutCue: 25),
                style: style, triggerPositionSeconds: 10
            )
            let plan = try await service.startTransition(request: request)
            let initial = await service.snapshot
            XCTAssertEqual(initial.executedEventCount, 0, "Future trigger executed early: \(style)")
            XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
            XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
            XCTAssertTrue(coordinator.deckAGraph.masterEchoNode.bypass)
            do {
                for time in [0.02, 3.52, 9.99] {
                    let commands = try await service.advance(to: time)
                    XCTAssertTrue(commands.isEmpty)
                }
                _ = try await service.advance(to: plan.startTimestampSeconds)
                _ = try await service.advance(to: plan.endTimestampSeconds)
            } catch {
                XCTFail("Actual playhead must advance without regression for \(style): \(error)")
                _ = await service.cancelTransition()
                continue
            }
            let end = await service.snapshot
            XCTAssertEqual(end.state, .completed)
            XCTAssertEqual(end.remainingEventCount, 0)
            XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        }
    }

    func testPlayingIncomingStaysSilentUntilQuantizedStartAtBothEndpoints() async throws {
        for outgoing: DeckIdentifier in [.deckA, .deckB] {
            let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
            let service = coordinator.transitionExecutionService
            let out = outgoing == .deckA ? coordinator.deckAGraph : coordinator.deckBGraph
            let incoming = outgoing == .deckA ? coordinator.deckBGraph : coordinator.deckAGraph
            let url = try createTestWavFile()
            defer { try? FileManager.default.removeItem(at: url) }
            try out.loadTrack(url: url)
            try incoming.loadTrack(url: url)
            out.seek(to: 3.5)
            out.play()
            incoming.isCueActive = true
            incoming.play()
            coordinator.setCrossfader(position: outgoing == .deckA ? 0 : 1)
            XCTAssertEqual(incoming.volume, 1)
            XCTAssertEqual(incoming.effectiveMasterGain, 0)
            let cueGeneration = incoming.cueScheduleStartSecondsForTesting
            let request = TransitionRequest(
                outgoingTrack: makeDescriptor(deck: outgoing, duration: 30, bpm: 120, mixOutCue: 3.5),
                incomingTrack: makeDescriptor(deck: incoming.deckId, duration: 30, bpm: 120, mixOutCue: 25),
                style: .beatSyncedBassSwap(bars: 8, allowFallbackToFilter: false),
                triggerPositionSeconds: 3.5
            )
            let plan = try await service.startTransition(request: request)
            XCTAssertEqual(plan.startTimestampSeconds, 4)
            XCTAssertEqual(incoming.effectiveMasterGain, 0, "Routing exposed already-playing incoming")
            XCTAssertEqual(incoming.masterFaderNode.outputVolume, 0)
            XCTAssertEqual(incoming.cueFaderNode.outputVolume, 1)
            XCTAssertTrue(incoming.isCueActive)
            XCTAssertEqual(incoming.cueScheduleStartSecondsForTesting, cueGeneration)
            for time in [3.52, 3.99] {
                let commands = try await service.advance(to: time)
                XCTAssertTrue(commands.isEmpty)
                XCTAssertEqual(incoming.effectiveMasterGain, 0)
            }
            _ = try await service.advance(to: 4)
            XCTAssertGreaterThan(incoming.effectiveMasterGain, 0)
            XCTAssertEqual(incoming.cueFaderNode.outputVolume, 1)
            _ = try await service.advance(to: plan.endTimestampSeconds)
            XCTAssertEqual(incoming.effectiveMasterGain, 1)
            XCTAssertEqual(out.effectiveMasterGain, 0)
        }
    }

    func testCancellationAfterCompletionLeavesHandoffUntouched() async throws {
        for outgoing: DeckIdentifier in [.deckA, .deckB] {
            let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
            let service = coordinator.transitionExecutionService
            let out = outgoing == .deckA ? coordinator.deckAGraph : coordinator.deckBGraph
            let incoming = outgoing == .deckA ? coordinator.deckBGraph : coordinator.deckAGraph
            let url = try createTestWavFile(durationSeconds: 20)
            defer { try? FileManager.default.removeItem(at: url) }
            try out.loadTrack(url: url)
            try incoming.loadTrack(url: url)
            out.play()
            coordinator.setCrossfader(position: outgoing == .deckA ? 0 : 1)
            let plan = try await service.startTransition(request: TransitionRequest(
                outgoingTrack: makeDescriptor(deck: outgoing, duration: 20, bpm: 120, mixOutCue: 2),
                incomingTrack: makeDescriptor(deck: incoming.deckId, duration: 20, bpm: 120, mixOutCue: 18),
                style: .filterEchoWash(durationSeconds: 2), triggerPositionSeconds: 2
            ))
            _ = try await service.advance(to: plan.endTimestampSeconds)
            let completed = await service.snapshot
            let incomingGeneration = incoming.scheduleGeneration
            let outgoingGeneration = out.scheduleGeneration
            let crossfader = coordinator.crossfaderPosition
            for _ in 0..<2 {
                let commands = await service.cancelTransition()
                XCTAssertTrue(commands.isEmpty)
                let cancelled = await service.snapshot
                XCTAssertEqual(cancelled, completed)
                XCTAssertEqual(coordinator.crossfaderPosition, crossfader)
                XCTAssertEqual(incoming.effectiveMasterGain, 1)
                XCTAssertTrue(incoming.isMasterPlaying)
                XCTAssertFalse(out.isMasterPlaying)
                XCTAssertEqual(incoming.scheduleGeneration, incomingGeneration)
                XCTAssertEqual(out.scheduleGeneration, outgoingGeneration)
            }
        }
    }

    func testTrackThatPlaysToItsEndIsNoLongerAudible() throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        try coordinator.masterAudioEngine.rawEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try coordinator.cueAudioEngine.rawEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try coordinator.start()
        defer { coordinator.stop() }
        let url = try createTestWavFile(durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        nonisolated(unsafe) var finish: (() -> Void)?
        coordinator.deckAGraph.segmentCompletionObserverForTesting = { role, completion in
            if role == .master { finish = completion }
        }
        try coordinator.deckAGraph.loadTrack(url: url)
        coordinator.deckAGraph.play()
        XCTAssertTrue(coordinator.deckAGraph.isMasterAudible)
        // The player calls this when the scheduled audio runs out.
        try XCTUnwrap(finish)()
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying, "The transport still reports started")
        XCTAssertFalse(coordinator.deckAGraph.isMasterAudible, "Nothing is sent to the room any more")
    }

    func testAutoPilotArmedWhilePausedFiresAfterCoordinatorResume() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let master = coordinator.masterAudioEngine.rawEngine
        try master.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try coordinator.cueAudioEngine.rawEngine.enableManualRenderingMode(
            .offline, format: format, maximumFrameCount: 4096
        )
        try coordinator.start()
        defer { coordinator.stop() }
        let url = try createTestWavFile(durationSeconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        coordinator.deckAGraph.play()
        coordinator.pause()
        let fired = expectation(description: "Production driver schedules incoming after resume")
        coordinator.deckBGraph.segmentCompletionObserverForTesting = { role, _ in
            if role == .master { fired.fulfill() }
        }
        try await service.armAutoPilot(request: TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 10, bpm: 120, mixOutCue: 0.1),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 10, bpm: 120, mixOutCue: 8),
            style: .filterEchoWash(durationSeconds: 1)
        ))
        let armed = await service.snapshot
        XCTAssertTrue(armed.isAutoPilotArmed)
        XCTAssertFalse(coordinator.masterAudioEngine.isRunning)
        try coordinator.start()
        // Render actual source audio past mixOutCue; no forced tick or duplicated driver logic.
        for _ in 0..<4 { try render(master) }
        XCTAssertGreaterThan(coordinator.deckAGraph.masterPlayheadSeconds, 0.1)
        await fulfillment(of: [fired], timeout: 1)
        let snapshot = await service.snapshot
        XCTAssertFalse(snapshot.isAutoPilotArmed)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        coordinator.monitor.performOnControlQueue {
            coordinator.deckBGraph.segmentCompletionObserverForTesting = nil
        }
        _ = await service.cancelTransition()
    }

    func testPausedArmedDriverDoesNotRetainCoordinatorOrService() async throws {
        weak var releasedCoordinator: AudioEngineCoordinator?
        weak var releasedService: TransitionExecutionService?
        let url = try createTestWavFile(durationSeconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
            let service = coordinator.transitionExecutionService
            releasedCoordinator = coordinator
            releasedService = service
            try coordinator.deckAGraph.loadTrack(url: url)
            try coordinator.deckBGraph.loadTrack(url: url)
            try await service.armAutoPilot(request: TransitionRequest(
                outgoingTrack: makeDescriptor(deck: .deckA, duration: 10, bpm: 120, mixOutCue: 2),
                incomingTrack: makeDescriptor(deck: .deckB, duration: 10, bpm: 120, mixOutCue: 8),
                style: .filterEchoWash(durationSeconds: 1)
            ))
        }
        XCTAssertNil(releasedCoordinator)
        XCTAssertNil(releasedService)
    }

    func testDisabledPausedAutoPilotDoesNotRestartAfterResume() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let master = coordinator.masterAudioEngine.rawEngine
        try master.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try coordinator.cueAudioEngine.rawEngine.enableManualRenderingMode(
            .offline, format: format, maximumFrameCount: 4096
        )
        let url = try createTestWavFile(durationSeconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        coordinator.deckAGraph.play()
        let unexpectedSchedule = expectation(description: "Disabled driver must not schedule incoming")
        unexpectedSchedule.isInverted = true
        coordinator.deckBGraph.segmentCompletionObserverForTesting = { role, _ in
            if role == .master { unexpectedSchedule.fulfill() }
        }
        try await service.armAutoPilot(request: TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 10, bpm: 120, mixOutCue: 0.1),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 10, bpm: 120, mixOutCue: 8),
            style: .filterEchoWash(durationSeconds: 1)
        ))
        await service.disableAutoPilot()
        try coordinator.start()
        defer { coordinator.stop() }
        for _ in 0..<4 { try render(master) }
        await fulfillment(of: [unexpectedSchedule], timeout: 0.1)
        let snapshot = await service.snapshot
        XCTAssertEqual(snapshot.state, .idle)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
    }

    func testRetainedServiceRejectsNewWorkAfterCoordinatorRelease() async throws {
        let service: TransitionExecutionService
        weak var releasedCoordinator: AudioEngineCoordinator?
        let url = try createTestWavFile(durationSeconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
            releasedCoordinator = coordinator
            service = coordinator.transitionExecutionService
            try coordinator.deckAGraph.loadTrack(url: url)
            try coordinator.deckBGraph.loadTrack(url: url)
        }
        XCTAssertNil(releasedCoordinator)
        let request = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 10, bpm: 120, mixOutCue: 2),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 10, bpm: 120, mixOutCue: 8),
            style: .filterEchoWash(durationSeconds: 1)
        )
        do {
            _ = try await service.startTransition(request: request)
            XCTFail("Starting without a coordinator must fail before graph mutations")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .invalidRequest("Audio engine coordinator is no longer available."))
        }
        do {
            _ = try await service.armAutoPilot(request: request)
            XCTFail("Arming without a coordinator must fail before committing armed state")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .invalidRequest("Audio engine coordinator is no longer available."))
        }
        let commands = try await service.tick()
        XCTAssertTrue(commands.isEmpty)
        let snapshot = await service.snapshot
        XCTAssertEqual(snapshot.state, .idle)
    }

    func testIncomingScheduleChangesCancelBeforeOutgoingCompletion() async throws {
        enum IncomingChange: CaseIterable {
            case reloadSameURL, reloadDifferentURL, seek
        }
        let url = try createTestWavFile(durationSeconds: 12)
        let replacementURL = try createTestWavFile(durationSeconds: 12)
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: replacementURL)
        }
        for outgoing: DeckIdentifier in [.deckA, .deckB] {
            for change in IncomingChange.allCases {
                let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
                let service = coordinator.transitionExecutionService
                let out = outgoing == .deckA ? coordinator.deckAGraph : coordinator.deckBGraph
                let incoming = outgoing == .deckA ? coordinator.deckBGraph : coordinator.deckAGraph
                try out.loadTrack(url: url)
                try incoming.loadTrack(url: url)
                out.seek(to: 2)
                out.play()
                let endpoint: Float = outgoing == .deckA ? 0 : 1
                coordinator.setCrossfader(position: endpoint)
                let incomingBeforeSetup = incoming.scheduleGeneration
                let outgoingGeneration = out.scheduleGeneration
                let plan = try await service.startTransition(request: TransitionRequest(
                    outgoingTrack: makeDescriptor(deck: outgoing, duration: 12, bpm: 120, mixOutCue: 2),
                    incomingTrack: makeDescriptor(deck: incoming.deckId, duration: 12, bpm: 120, mixOutCue: 10),
                    style: .filterEchoWash(durationSeconds: 4), triggerPositionSeconds: 2
                ))
                XCTAssertGreaterThan(incoming.scheduleGeneration, incomingBeforeSetup)
                XCTAssertTrue(incoming.isMasterPlaying)
                _ = try await service.advance(to: 3)
                XCTAssertGreaterThan(incoming.effectiveMasterGain, 0)
                let incomingBeforeChange = incoming.scheduleGeneration
                switch change {
                case .reloadSameURL:
                    try incoming.loadTrack(url: url)
                    XCTAssertEqual(incoming.loadedTrackURL, url)
                case .reloadDifferentURL:
                    try incoming.loadTrack(url: replacementURL)
                    XCTAssertEqual(incoming.loadedTrackURL, replacementURL)
                case .seek:
                    incoming.seek(to: 1.25)
                }
                XCTAssertGreaterThan(incoming.scheduleGeneration, incomingBeforeChange)
                // A skipped tick reaching completion must invalidate before fading/stopping outgoing audio.
                let commands = try await service.advance(to: plan.endTimestampSeconds)
                let snapshot = await service.snapshot
                XCTAssertEqual(snapshot.state, .cancelled, "Incoming change must cancel: \(change)")
                XCTAssertFalse(commands.contains(.stop(deck: outgoing)))
                XCTAssertTrue(out.isMasterPlaying)
                XCTAssertEqual(out.scheduleGeneration, outgoingGeneration)
                XCTAssertEqual(out.effectiveMasterGain, 1)
                XCTAssertEqual(out.masterFaderNode.outputVolume, 1)
                XCTAssertEqual(coordinator.crossfaderPosition, endpoint)
                XCTAssertEqual(incoming.effectiveMasterGain, 0)
                XCTAssertFalse(incoming.isMasterPlaying)
                let repeatedCancel = await service.cancelTransition()
                XCTAssertTrue(repeatedCancel.isEmpty)
            }
        }
    }

    func testCompletedTransitionArmsReverseAndDisarmsWithCleanSnapshots() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let url = try createTestWavFile(durationSeconds: 20)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        coordinator.deckAGraph.seek(to: 2)
        coordinator.deckAGraph.play()
        coordinator.setCrossfader(position: 0)
        let plan = try await service.startTransition(request: TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 20, bpm: 120, mixOutCue: 2),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 20, bpm: 120, mixOutCue: 18),
            style: .filterEchoWash(durationSeconds: 2), triggerPositionSeconds: 2
        ))
        _ = try await service.advance(to: plan.endTimestampSeconds)
        let completed = await service.snapshot
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.progress, 1)
        let incomingGeneration = coordinator.deckBGraph.scheduleGeneration
        let outgoingGeneration = coordinator.deckAGraph.scheduleGeneration
        let reverse = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckB, duration: 20, bpm: 120, mixOutCue: 10),
            incomingTrack: makeDescriptor(deck: .deckA, duration: 20, bpm: 120, mixOutCue: 18),
            style: .filterEchoWash(durationSeconds: 2), triggerPositionSeconds: 10
        )
        let invalidDuration = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckB, duration: 19, bpm: 120, mixOutCue: 10),
            incomingTrack: reverse.incomingTrack, style: reverse.style, triggerPositionSeconds: 10
        )
        do {
            _ = try await service.armAutoPilot(request: invalidDuration)
            XCTFail("Failed arming must preserve completed data")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .trackMismatch(deck: .deckB, expectedDuration: 19, actualDuration: 20))
        }
        let afterInvalidDuration = await service.snapshot
        XCTAssertEqual(afterInvalidDuration, completed)
        let pastTrigger = TransitionRequest(
            outgoingTrack: reverse.outgoingTrack, incomingTrack: reverse.incomingTrack,
            style: reverse.style, triggerPositionSeconds: 0
        )
        do {
            _ = try await service.armAutoPilot(request: pastTrigger)
            XCTFail("Trigger validation must finish before clearing completed data")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .playheadPastTrigger(current: 0, trigger: 0))
        }
        let afterPastTrigger = await service.snapshot
        XCTAssertEqual(afterPastTrigger, completed)
        _ = try await service.armAutoPilot(request: reverse)
        let armed = await service.snapshot
        XCTAssertEqual(armed.state, .armed(request: reverse, triggerPosition: 10))
        XCTAssertEqual(armed.outgoingDeck, .deckB)
        XCTAssertEqual(armed.incomingDeck, .deckA)
        XCTAssertNil(armed.activePlan)
        XCTAssertEqual(armed.progress, 0)
        XCTAssertEqual(armed.executedEventCount, 0)
        XCTAssertEqual(armed.remainingEventCount, 0)
        XCTAssertEqual(armed.currentPlayheadSeconds, coordinator.deckBGraph.masterPlayheadSeconds)
        XCTAssertEqual(armed.armedRequest, reverse)
        XCTAssertTrue(armed.isAutoPilotArmed)
        do {
            _ = try await service.armAutoPilot(request: invalidDuration)
            XCTFail("Failed rearming must preserve valid armed request")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .trackMismatch(deck: .deckB, expectedDuration: 19, actualDuration: 20))
        }
        let afterInvalidRearm = await service.snapshot
        XCTAssertEqual(afterInvalidRearm, armed)
        await service.disableAutoPilot()
        let idle = await service.snapshot
        XCTAssertEqual(idle.state, .idle)
        XCTAssertNil(idle.activePlan)
        XCTAssertNil(idle.outgoingDeck)
        XCTAssertNil(idle.incomingDeck)
        XCTAssertNil(idle.currentPlayheadSeconds)
        XCTAssertNil(idle.armedRequest)
        XCTAssertFalse(idle.isAutoPilotArmed)
        XCTAssertEqual(idle.progress, 0)
        XCTAssertEqual(idle.executedEventCount, 0)
        XCTAssertEqual(idle.remainingEventCount, 0)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1)
        XCTAssertEqual(coordinator.crossfaderPosition, 1)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, incomingGeneration)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        let idleCancel = await service.cancelTransition()
        XCTAssertTrue(idleCancel.isEmpty)
        let afterCancel = await service.snapshot
        XCTAssertEqual(afterCancel, idle)
        _ = try await service.armAutoPilot(request: reverse)
        let armedCancelCommands = await service.cancelTransition()
        XCTAssertTrue(armedCancelCommands.isEmpty)
        let afterArmedCancel = await service.snapshot
        XCTAssertEqual(afterArmedCancel.state, .idle)
        XCTAssertNil(afterArmedCancel.activePlan)
        XCTAssertNil(afterArmedCancel.armedRequest)
        XCTAssertNil(afterArmedCancel.outgoingDeck)
        XCTAssertEqual(afterArmedCancel.progress, 0)
        XCTAssertEqual(afterArmedCancel.executedEventCount, 0)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.crossfaderPosition, 1)
    }

    func testIncomingReloadWhileArmedDisarmsWithoutConsumingOutgoingOneShot() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let url = try createTestWavFile(durationSeconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        coordinator.deckAGraph.play()
        coordinator.setCrossfader(position: 0)
        let outgoingGeneration = coordinator.deckAGraph.scheduleGeneration
        let request = TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 10, bpm: 120, mixOutCue: 2),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 10, bpm: 120, mixOutCue: 8),
            style: .filterEchoWash(durationSeconds: 2), triggerPositionSeconds: 2
        )
        _ = try await service.armAutoPilot(request: request)
        try coordinator.deckBGraph.loadTrack(url: url)
        let invalidatedCommands = try await service.tick(playheadSeconds: 2)
        XCTAssertTrue(invalidatedCommands.isEmpty)
        let invalidated = await service.snapshot
        XCTAssertEqual(invalidated.state, .idle)
        XCTAssertNil(invalidated.activePlan)
        XCTAssertNil(invalidated.armedRequest)
        XCTAssertNil(invalidated.outgoingDeck)
        XCTAssertEqual(coordinator.crossfaderPosition, 0)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)

        // Rearm at the same outgoing generation: invalidation must not consume its one-shot identity.
        _ = try await service.armAutoPilot(request: request)
        _ = try await service.tick(playheadSeconds: 2)
        let started = await service.snapshot
        XCTAssertFalse(started.isAutoPilotArmed)
        XCTAssertNotNil(started.activePlan)
        let incomingBeforeOwnedSeek = coordinator.deckBGraph.scheduleGeneration
        _ = try await service.advance(to: 2)
        XCTAssertGreaterThan(coordinator.deckBGraph.scheduleGeneration, incomingBeforeOwnedSeek)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        let masterGenerationBeforeCueSeek = coordinator.deckBGraph.scheduleGeneration
        coordinator.deckBGraph.seekCue(to: 1)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, masterGenerationBeforeCueSeek)
        _ = try await service.advance(to: 3)
        _ = try await service.advance(to: 4)
        let completed = await service.snapshot
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
    }

    func testFailedAutoPilotStartCanRearmSameOutgoingGenerationAndComplete() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let url = try createTestWavFile(durationSeconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        coordinator.deckAGraph.play()
        coordinator.setCrossfader(position: 0)
        let outgoingGeneration = coordinator.deckAGraph.scheduleGeneration
        let incomingGeneration = coordinator.deckBGraph.scheduleGeneration
        let outgoing = makeDescriptor(deck: .deckA, duration: 30, bpm: 120, mixOutCue: 10)
        let incoming = makeDescriptor(deck: .deckB, duration: 30, bpm: 120, mixOutCue: 25)
        let first = TransitionRequest(
            outgoingTrack: outgoing, incomingTrack: incoming,
            style: .filterEchoWash(durationSeconds: 2), triggerPositionSeconds: 10
        )
        _ = try await service.armAutoPilot(request: first)
        let armedBeforeFailure = await service.snapshot
        coordinator.setCrossfader(position: 1)
        do {
            _ = try await service.tick(playheadSeconds: 10)
            XCTFail("Muted outgoing routing must reject startup")
        } catch let error as TransitionExecutionServiceError {
            XCTAssertEqual(error, .incompatibleCrossfaderRouting(deck: .deckA, crossfaderPosition: 1))
        }
        let failed = await service.snapshot
        XCTAssertEqual(failed, armedBeforeFailure, "Startup must preserve coherent armed state until driver error cleanup")
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, incomingGeneration)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.crossfaderPosition, 1)

        coordinator.setCrossfader(position: 0)
        let retry = TransitionRequest(
            outgoingTrack: outgoing, incomingTrack: incoming,
            style: first.style, triggerPositionSeconds: 14
        )
        let plan = try await service.armAutoPilot(request: retry)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        _ = try await service.tick(playheadSeconds: 14)
        let started = await service.snapshot
        XCTAssertNotNil(started.activePlan, "Failed startup must not consume the outgoing generation")
        XCTAssertFalse(started.isAutoPilotArmed)
        if case .inProgress(let style, _) = started.state {
            XCTAssertEqual(style, retry.style)
        } else {
            XCTFail("Retry must start the transition")
        }
        _ = try await service.advance(to: 14)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        let incomingAfterStart = coordinator.deckBGraph.scheduleGeneration
        let repeated = try await service.tick(playheadSeconds: 14)
        XCTAssertTrue(repeated.isEmpty)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, incomingAfterStart)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        _ = try await service.advance(to: plan.endTimestampSeconds)
        let completed = await service.snapshot
        XCTAssertEqual(completed.state, .completed)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 1)
        XCTAssertEqual(coordinator.crossfaderPosition, 1)
    }

    func testDriverStartupFailureDisarmsAndAllowsRetryWithoutDoubleFire() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let master = coordinator.masterAudioEngine.rawEngine
        try master.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 44100)
        try coordinator.cueAudioEngine.rawEngine.enableManualRenderingMode(
            .offline, format: format, maximumFrameCount: 44100
        )
        let url = try createTestWavFile(durationSeconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        try coordinator.start()
        defer { coordinator.stop() }
        coordinator.deckAGraph.play()
        coordinator.setCrossfader(position: 0)
        let outgoingGeneration = coordinator.deckAGraph.scheduleGeneration
        let incomingGeneration = coordinator.deckBGraph.scheduleGeneration
        let outgoing = makeDescriptor(deck: .deckA, duration: 30, bpm: 120, mixOutCue: 10)
        let incoming = makeDescriptor(deck: .deckB, duration: 30, bpm: 120, mixOutCue: 25)
        let first = TransitionRequest(
            outgoingTrack: outgoing, incomingTrack: incoming,
            style: .filterEchoWash(durationSeconds: 2), triggerPositionSeconds: 10
        )
        let failed = expectation(description: "Actual driver catches incompatible routing and cleans up")
        await service.setDriverErrorObserverForTesting { error in
            XCTAssertEqual(
                error as? TransitionExecutionServiceError,
                .incompatibleCrossfaderRouting(deck: .deckA, crossfaderPosition: 1)
            )
            failed.fulfill()
        }
        _ = try await service.armAutoPilot(request: first)
        coordinator.setCrossfader(position: 1)
        // Advance the real source clock across 10s while preventing interleaved render/control mutations.
        try coordinator.monitor.performOnControlQueue {
            for _ in 0..<11 { try render(master, frames: 44100) }
        }
        XCTAssertGreaterThan(coordinator.deckAGraph.masterPlayheadSeconds, 10)
        XCTAssertLessThan(coordinator.deckAGraph.masterPlayheadSeconds, 14)
        await fulfillment(of: [failed], timeout: 2)
        await service.setDriverErrorObserverForTesting(nil)
        let afterFailure = await service.snapshot
        XCTAssertEqual(afterFailure.state, .idle)
        XCTAssertNil(afterFailure.activePlan)
        XCTAssertNil(afterFailure.armedRequest)
        XCTAssertEqual(afterFailure.executedEventCount, 0)
        XCTAssertFalse(afterFailure.isAutoPilotArmed)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        XCTAssertEqual(coordinator.deckBGraph.scheduleGeneration, incomingGeneration)
        XCTAssertTrue(coordinator.masterAudioEngine.isRunning)

        coordinator.setCrossfader(position: 0)
        let retry = TransitionRequest(
            outgoingTrack: outgoing, incomingTrack: incoming,
            style: first.style, triggerPositionSeconds: 14
        )
        let started = expectation(description: "Actual driver starts same-generation retry at 14s")
        coordinator.monitor.performOnControlQueue {
            coordinator.deckBGraph.segmentCompletionObserverForTesting = { role, _ in
                if role == .master { started.fulfill() }
            }
        }
        _ = try await service.armAutoPilot(request: retry)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        try coordinator.monitor.performOnControlQueue {
            for _ in 0..<4 { try render(master, frames: 44100) }
        }
        XCTAssertGreaterThan(coordinator.deckAGraph.masterPlayheadSeconds, 14)
        XCTAssertLessThan(coordinator.deckAGraph.masterPlayheadSeconds, 16)
        await fulfillment(of: [started], timeout: 2)
        let inProgress = await service.snapshot
        XCTAssertNotNil(inProgress.activePlan)
        XCTAssertFalse(inProgress.isAutoPilotArmed)
        XCTAssertTrue(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        coordinator.monitor.performOnControlQueue {
            coordinator.deckBGraph.segmentCompletionObserverForTesting = nil
        }
        // A successful start consumes its shot even if cancelled before outgoing transport changes generation.
        _ = await service.cancelTransition()
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        let incomingAfterCancel = coordinator.deckBGraph.scheduleGeneration
        _ = try await service.armAutoPilot(request: TransitionRequest(
            outgoingTrack: outgoing, incomingTrack: incoming,
            style: first.style, triggerPositionSeconds: 18
        ))
        // A deliberate re-arm after a cancelled shot is the DJ's intent, not a double fire: it fires once more.
        _ = try await service.tick(playheadSeconds: 18)
        if case .inProgress = await service.snapshot.state {} else { XCTFail("Re-armed AutoPilot must fire") }
        // Without a new arm, the same shot never fires twice.
        _ = await service.cancelTransition()
        let noRearm = try await service.tick(playheadSeconds: 19)
        XCTAssertTrue(noRearm.isEmpty)
        _ = incomingAfterCancel
    }

    func testHardCutHoldsPlayingIncomingAtSelectedDownbeatUntilAudibleCut() async throws {
        let sampleRate = 44100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        func makeTrack(incomingMarker: Bool) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("cut_onset_\(UUID().uuidString).wav")
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let frames = AVAudioFrameCount(sampleRate * 8)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<Int(frames) {
                let time = Double(frame) / sampleRate
                // Only the selected 2s downbeat has a loud onset. A 0.5s-late cut exposes the quiet region.
                let amplitude = time >= 2 && time < 2.04 ? 0.65 : 0.04
                let sample: Float = incomingMarker ? Float(sin(2 * .pi * 880 * time) * amplitude) : 0
                channels[0][frame] = sample
                channels[1][frame] = sample
            }
            try file.write(from: buffer)
            return url
        }
        func renderPeak(_ engine: AVAudioEngine, frames: AVAudioFrameCount) throws -> Float {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: frames))
            XCTAssertEqual(try engine.renderOffline(frames, to: buffer), .success)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            var peak: Float = 0
            for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[0][frame])) }
            return peak
        }
        func cueSampleTime(_ deck: DeckAudioGraph) throws -> AVAudioFramePosition {
            let renderTime = try XCTUnwrap(deck.cuePlayerNode.lastRenderTime)
            return try XCTUnwrap(deck.cuePlayerNode.playerTime(forNodeTime: renderTime)).sampleTime
        }
        let outgoingURL = try makeTrack(incomingMarker: false)
        let incomingURL = try makeTrack(incomingMarker: true)
        defer {
            try? FileManager.default.removeItem(at: outgoingURL)
            try? FileManager.default.removeItem(at: incomingURL)
        }
        for outgoing: DeckIdentifier in [.deckA, .deckB] {
            let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
            coordinator.masterAudioEngine.limiterNode.bypass = true // Sample-accurate silence checks: the master limiter's lookahead tail is out of scope here.
            let service = coordinator.transitionExecutionService
            let master = coordinator.masterAudioEngine.rawEngine
            let cue = coordinator.cueAudioEngine.rawEngine
            try master.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 44100)
            try cue.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 44100)
            try coordinator.start()
            defer { coordinator.stop() }
            let out = outgoing == .deckA ? coordinator.deckAGraph : coordinator.deckBGraph
            let incoming = outgoing == .deckA ? coordinator.deckBGraph : coordinator.deckAGraph
            try out.loadTrack(url: outgoingURL)
            try incoming.loadTrack(url: incomingURL)
            coordinator.setCrossfader(position: outgoing == .deckA ? 0 : 1)
            incoming.seek(to: 0.5)
            incoming.isCueActive = true
            incoming.play()
            incoming.seekCue(to: 4.5)
            incoming.playCue()
            try coordinator.monitor.performOnControlQueue {
                _ = try renderPeak(master, frames: 4096)
                _ = try renderPeak(cue, frames: 4096)
            }
            XCTAssertGreaterThan(incoming.masterPlayheadSeconds, 0.5, "Incoming must actually render before preparation")
            let cueStart = incoming.cueScheduleStartSecondsForTesting
            let cueBefore = try cueSampleTime(incoming)
            out.seek(to: 3.5)
            out.play()
            let plan = try await service.startTransition(request: TransitionRequest(
                outgoingTrack: makeDescriptor(deck: outgoing, duration: 8, bpm: 120, mixOutCue: 3.5),
                incomingTrack: makeDescriptor(deck: incoming.deckId, duration: 8, bpm: 120, mixOutCue: 6, startTrimCue: 2),
                style: .hardCutOnDrop(bars: 1, allowFallbackToFilter: false), triggerPositionSeconds: 3.5
            ))
            XCTAssertEqual(plan.startTimestampSeconds, 3.5)
            XCTAssertEqual(plan.endTimestampSeconds, 4)
            let selectedPosition = try XCTUnwrap(plan.events.compactMap { event -> Double? in
                if case .seek(let deck, let position) = event.command, deck == incoming.deckId { return position }
                return nil
            }.first)
            XCTAssertEqual(selectedPosition, 2)
            // Keep control-plane ticks outside this render interval so the before-cut measurements are deterministic.
            let held = try coordinator.monitor.performOnControlQueue {
                let silentPeak = try renderPeak(master, frames: 22050)
                let cuePeak = try renderPeak(cue, frames: 22050)
                return (incoming.masterPlayheadSeconds, incoming.isMasterPlaying,
                        out.masterPlayheadSeconds, silentPeak, cuePeak,
                        incoming.cueScheduleStartSecondsForTesting, try cueSampleTime(incoming))
            }
            XCTAssertEqual(held.0, selectedPosition, accuracy: 1 / sampleRate, "Incoming source drifted during quantization hold")
            XCTAssertFalse(held.1)
            XCTAssertGreaterThanOrEqual(held.2, plan.endTimestampSeconds, "Actual source clock must reach the quantized cut")
            XCTAssertLessThan(held.3, 0.0001, "Incoming must stay inaudible before cut")
            XCTAssertGreaterThan(held.4, 0.02, "Independent cue must keep rendering")
            XCTAssertEqual(held.5, cueStart, "Preparing master must not reposition independent cue")
            XCTAssertGreaterThan(held.6 - cueBefore, 17640, "Independent cue must advance during the master hold")
            _ = try await service.advance(to: 4)
            let completed = await service.snapshot
            XCTAssertEqual(completed.state, .completed)
            XCTAssertTrue(incoming.isMasterPlaying)
            XCTAssertFalse(out.isMasterPlaying)
            let readAheadPlayhead = incoming.masterPlayheadSeconds
            let audiblePeak = try coordinator.monitor.performOnControlQueue {
                try renderPeak(master, frames: 8820)
            }
            print("Hard-cut evidence \(outgoing): selected=\(selectedPosition), held=\(held.0), readAhead=\(readAheadPlayhead), peak=\(audiblePeak)")
            XCTAssertGreaterThan(audiblePeak, 0.3, "Cut must expose the selected loud downbeat, not the quiet source 0.5s later")
            XCTAssertEqual(incoming.effectiveMasterGain, 1)
        }
    }

    func testExternalIncomingSeekDuringHardCutHoldStillCancelsSafely() async throws {
        let coordinator = AudioEngineCoordinator(hal: MockAudioHardware())
        let service = coordinator.transitionExecutionService
        let url = try createTestWavFile(durationSeconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        try coordinator.deckAGraph.loadTrack(url: url)
        try coordinator.deckBGraph.loadTrack(url: url)
        coordinator.deckAGraph.seek(to: 3.5)
        coordinator.deckAGraph.play()
        coordinator.deckBGraph.play()
        coordinator.setCrossfader(position: 0)
        _ = try await service.startTransition(request: TransitionRequest(
            outgoingTrack: makeDescriptor(deck: .deckA, duration: 12, bpm: 120, mixOutCue: 3.5),
            incomingTrack: makeDescriptor(deck: .deckB, duration: 12, bpm: 120, mixOutCue: 10),
            style: .hardCutOnDrop(bars: 1, allowFallbackToFilter: false), triggerPositionSeconds: 3.5
        ))
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        let ownedGeneration = coordinator.deckBGraph.scheduleGeneration
        let outgoingGeneration = coordinator.deckAGraph.scheduleGeneration
        coordinator.deckBGraph.seek(to: 1)
        XCTAssertGreaterThan(coordinator.deckBGraph.scheduleGeneration, ownedGeneration)
        _ = try await service.advance(to: 4)
        let cancelled = await service.snapshot
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(coordinator.deckAGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckAGraph.scheduleGeneration, outgoingGeneration)
        XCTAssertEqual(coordinator.deckAGraph.effectiveMasterGain, 1)
        XCTAssertEqual(coordinator.crossfaderPosition, 0)
        XCTAssertFalse(coordinator.deckBGraph.isMasterPlaying)
        XCTAssertEqual(coordinator.deckBGraph.effectiveMasterGain, 0)
    }

}
