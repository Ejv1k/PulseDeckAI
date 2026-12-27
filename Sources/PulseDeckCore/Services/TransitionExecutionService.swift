import Foundation
import AVFoundation

// MARK: - Transition Execution State

/// Observable lifecycle state of the transition execution service.
public enum TransitionExecutionState: Sendable, Equatable {
    /// Service is idle with no active transition and no armed AutoPilot.
    case idle

    /// Backend AutoPilot is armed with a validated pending request, awaiting the mixOutCue.
    case armed(request: TransitionRequest, triggerPosition: Double)

    /// A transition is actively rendering automation commands across the decks.
    case inProgress(style: TransitionStyle, progress: Double)

    /// The active transition completed all scheduled events and reached duration end.
    case completed

    /// The transition was aborted early with emergency recovery applied.
    case cancelled
}

// MARK: - Transition Execution Snapshot

/// Immutable telemetry snapshot of the transition execution subsystem.
public struct TransitionExecutionSnapshot: Sendable, Equatable {
    /// Current execution lifecycle state.
    public let state: TransitionExecutionState

    /// The active transition plan being executed, or nil if idle/armed.
    public let activePlan: TransitionPlan?

    /// Normalized progress of active transition from 0.0 to 1.0.
    public let progress: Double

    /// Outgoing deck identifier, if active or armed.
    public let outgoingDeck: DeckIdentifier?

    /// Incoming deck identifier, if active or armed.
    public let incomingDeck: DeckIdentifier?

    /// Current playhead position in seconds along the outgoing track timeline.
    public let currentPlayheadSeconds: Double?

    /// Count of discrete scheduled commands executed so far.
    public let executedEventCount: Int

    /// Count of discrete scheduled commands remaining in the active plan.
    public let remainingEventCount: Int

    /// True if backend AutoPilot is armed and awaiting mixOutCue trigger.
    public let isAutoPilotArmed: Bool

    /// Pending transition request held by armed AutoPilot.
    public let armedRequest: TransitionRequest?

    /// Current execution generation/epoch counter.
    public let generation: UInt64

    /// Why AutoPilot last disarmed itself without firing, for the UI; nil after a fresh arm or a fire.
    public let autoPilotNotice: String?

    public init(
        state: TransitionExecutionState,
        activePlan: TransitionPlan? = nil,
        progress: Double = 0.0,
        outgoingDeck: DeckIdentifier? = nil,
        incomingDeck: DeckIdentifier? = nil,
        currentPlayheadSeconds: Double? = nil,
        executedEventCount: Int = 0,
        remainingEventCount: Int = 0,
        isAutoPilotArmed: Bool = false,
        armedRequest: TransitionRequest? = nil,
        generation: UInt64 = 0,
        autoPilotNotice: String? = nil
    ) {
        self.state = state
        self.activePlan = activePlan
        self.progress = progress
        self.outgoingDeck = outgoingDeck
        self.incomingDeck = incomingDeck
        self.currentPlayheadSeconds = currentPlayheadSeconds
        self.executedEventCount = executedEventCount
        self.remainingEventCount = remainingEventCount
        self.isAutoPilotArmed = isAutoPilotArmed
        self.armedRequest = armedRequest
        self.generation = generation
        self.autoPilotNotice = autoPilotNotice
    }
}

// MARK: - Transition Execution Service Errors

/// Domain-specific errors thrown by the transition execution service.
public enum TransitionExecutionServiceError: LocalizedError, Sendable, Equatable {
    case trackNotLoaded(DeckIdentifier)
    case trackMismatch(deck: DeckIdentifier, expectedDuration: Double, actualDuration: Double)
    case transitionAlreadyInProgress
    case noTransitionInProgress
    case invalidRequest(String)
    case deckPlaybackNotActive(DeckIdentifier)
    case rateMismatch(expected: Float, actual: Float)
    case playheadPastTrigger(current: Double, trigger: Double)
    case nonFinitePlayhead(Double)
    case incompatibleCrossfaderRouting(deck: DeckIdentifier, crossfaderPosition: Float)

    public var errorDescription: String? {
        switch self {
        case .trackNotLoaded(let deck):
            return "No track is loaded on \(deck.rawValue) to execute transition."
        case .trackMismatch(let deck, let expected, let actual):
            return "Track duration mismatch on \(deck.rawValue): expected \(expected)s, actual \(actual)s."
        case .transitionAlreadyInProgress:
            return "A transition is already in progress. Cancel it before starting a new transition."
        case .noTransitionInProgress:
            return "No transition is currently in progress."
        case .invalidRequest(let reason):
            return "Invalid transition request: \(reason)"
        case .deckPlaybackNotActive(let deck):
            return "Playback on \(deck.rawValue) is not active."
        case .rateMismatch(let expected, let actual):
            return "Playback rate mismatch: expected \(expected)x, live deck rate is \(actual)x."
        case .playheadPastTrigger(let current, let trigger):
            return "Current playhead \(current)s is already past trigger position \(trigger)s."
        case .nonFinitePlayhead(let val):
            return "Playhead position must be finite, got: \(val)"
        case .incompatibleCrossfaderRouting(let deck, let crossfaderPosition):
            return "Incompatible crossfader routing: outgoing deck \(deck.rawValue) is muted at crossfader position \(crossfaderPosition)."
        }
    }
}

// MARK: - AutoPilot One-Shot Identity Key

private struct AutoPilotFiredKey: Hashable, Sendable {
    let deck: DeckIdentifier
    let generation: UInt64
}

// MARK: - Transition Execution Service

/// Production Swift 6 actor coordinating real-time automated DJ transitions and backend AutoPilot.
///
/// ## Architectural Guarantees:
/// - Actor Isolation: All mutable state machine, plan, driver task, and armed AutoPilot data are isolated within this actor.
/// - Deterministic Command Order: Executes discrete audio commands mapped deterministically via `TransitionStateMachine`.
/// - Exhaustive Command Mapping: Maps all commands (`setVolume`, `setEQ`, `setFilter`, `setRate`, `setEcho`, `seek`, `play`, `pause`, `stop`).
/// - Real Beat & Engine Time: Drives execution using outgoing player playhead derived from `AVAudioPlayerNode.playerTime`.
/// - Generation / Epoch Invalidation: Invalidates active plans or pending AutoPilot when outgoing rate, track, or transport changes.
/// - One-Shot AutoPilot: Fires exactly once per track generation when playhead reaches `mixOutCue`; no retry loops.
/// - Safe Recovery: Cancellation restores full unity volume and neutral DSP to outgoing deck while muting and stopping incoming deck.
public final class TransitionAutomationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    public var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }
    func setActive(_ value: Bool) { lock.lock(); active = value; lock.unlock() }
}

public actor TransitionExecutionService {

    private weak var coordinator: (any AudioEngineCoordinatorContract)?
    private let deckA: any DeckAudioGraphContract
    private let deckB: any DeckAudioGraphContract
    private let controlMonitor: OutputDeviceMonitor?
    private let planner: TransitionPlanner

    private var state: TransitionExecutionState = .idle {
        didSet {
            if case .inProgress = state { automationGate.setActive(true) } else { automationGate.setActive(false) }
        }
    }

    /// Readable from any thread (the UI's control-queue writes): true while a running transition drives the
    /// decks. Flipped before the first automation command, so a manual EQ write cannot slip in after it.
    public nonisolated let automationGate = TransitionAutomationGate()
    private var stateMachine: TransitionStateMachine?
    private var activePlan: TransitionPlan?
    /// The outgoing deck's EQ when the transition started. Automation may cut further but never lifts a
    /// band above it, so a bass the DJ had killed does not slam back in when the mix begins.
    /// Kept past `activePlan` so cancel recovery is clamped too; re-captured at every start.
    private var outgoingEQCeiling: (deck: DeckIdentifier, eq: EQ3BandParameters)?

    private var armedRequest: TransitionRequest?
    private var armedTriggerPosition: Double?

    private var executionGeneration: UInt64 = 0
    private var initialOutgoingRate: Float = 1.0
    /// Incoming deck tempo/key-lock before the plan retuned it; restored only on cancel.
    private var initialIncomingTimePitch: TimePitchParameters?
    /// Exact tempo the mix wants from the incoming deck, and how far (seconds) the playable steps let it slip.
    private var incomingRateTarget: Float?
    private var incomingSlip = 0.0
    /// The incoming deck of a hard cut already has its exact start; the plan must not touch it again.
    private var isCutStartSet = false
    /// How long before a hard cut the incoming deck gets its exact start.
    public static let cutLead = 0.15
    /// The deck clock runs this far ahead of what the fader mutes (measured), so the outgoing track would
    /// end before the beat.
    private static let faderDelay = 0.045
    private var autoPilotNotice: String?
    /// Outgoing rate the active plan was built for; pitch rides are bounded against this, not the last step.
    private var planOutgoingRate: Float = 1.0
    private var lastObservedDeckGeneration: [DeckIdentifier: UInt64] = [:]
    private var autoPilotFiredHistory: Set<AutoPilotFiredKey> = []
    private var initialCrossfaderPosition: Float?

    private var driverTask: Task<Void, Never>?
    private var driverGeneration: UInt64 = 0
    private var lastTickedPosition: Double?
    private var driverErrorObserverForTesting: (@Sendable (any Error) -> Void)?

    /// Observes driver errors after lifecycle cleanup, without replacing production clock or dispatch behavior.
    func setDriverErrorObserverForTesting(_ observer: (@Sendable (any Error) -> Void)?) {
        driverErrorObserverForTesting = observer
    }

    /// Initializes a new `TransitionExecutionService`.
    ///
    /// - Parameters:
    ///   - coordinator: Audio engine coordinator governing dual engines and deck audio graphs.
    ///   - planner: Deterministic transition planner instance.
    public init(
        coordinator: AudioEngineCoordinatorContract,
        planner: TransitionPlanner = TransitionPlanner()
    ) {
        self.coordinator = coordinator
        self.deckA = coordinator.deckA
        self.deckB = coordinator.deckB
        self.controlMonitor = (coordinator as? AudioEngineCoordinator)?.monitor
        self.planner = planner
    }

    deinit {
        driverTask?.cancel()
    }

    // MARK: - Public Observables

    /// Telemetry snapshot of the transition execution service.
    public var snapshot: TransitionExecutionSnapshot {
        currentSnapshot()
    }

    /// Fetches the current telemetry snapshot.
    public func currentSnapshot() -> TransitionExecutionSnapshot {
        let outDeck = activePlan?.outgoingDeck ?? armedRequest?.outgoingTrack.deck
        let inDeck = activePlan?.incomingDeck ?? armedRequest?.incomingTrack.deck
        let playhead = outDeck.map { currentPlayhead(for: $0) }
        let progress = stateMachine?.progress ?? 0.0
        let executed = stateMachine?.executedEventCount ?? 0
        let remaining = stateMachine?.remainingEventCount ?? 0
        let isArmed: Bool
        if case .armed = state {
            isArmed = true
        } else {
            isArmed = false
        }

        return TransitionExecutionSnapshot(
            state: state,
            activePlan: activePlan,
            progress: progress,
            outgoingDeck: outDeck,
            incomingDeck: inDeck,
            currentPlayheadSeconds: playhead,
            executedEventCount: executed,
            remainingEventCount: remaining,
            isAutoPilotArmed: isArmed,
            armedRequest: armedRequest,
            generation: executionGeneration,
            autoPilotNotice: autoPilotNotice
        )
    }

    // MARK: - Core Execution Controls

    /// Starts an automated transition matching the given request immediately against active deck audio graphs.
    ///
    /// - Parameter request: Validated transition request specifying tracks, style, and parameters.
    /// - Returns: Deterministic, immutable `TransitionPlan` being executed.
    /// - Throws: `TransitionExecutionServiceError` or `TransitionPlanningError` if preconditions are violated.
    @discardableResult
    public func startTransition(request: TransitionRequest) throws -> TransitionPlan {
        _ = try startTransitionInternal(request: request)
        guard let plan = activePlan else {
            throw TransitionExecutionServiceError.invalidRequest("Failed to calculate transition plan")
        }
        return plan
    }

    @discardableResult
    private func startTransitionInternal(request: TransitionRequest) throws -> [TransitionCommand] {
        try onAudioControlQueue { try startTransitionOnControlQueue(request: request) }
    }

    private func startTransitionOnControlQueue(request: TransitionRequest) throws -> [TransitionCommand] {
        guard coordinator != nil else {
            throw TransitionExecutionServiceError.invalidRequest("Audio engine coordinator is no longer available.")
        }
        if case .inProgress = state {
            throw TransitionExecutionServiceError.transitionAlreadyInProgress
        }

        try validateLoadedTracks(for: request)

        // Validate crossfader routing: outgoing deck must be audible on master
        let outDeck = request.outgoingTrack.deck
        let outWeight = (outDeck == .deckA) ? deckA.crossfaderWeight : deckB.crossfaderWeight
        guard outWeight > 1e-3 else {
            throw TransitionExecutionServiceError.incompatibleCrossfaderRouting(
                deck: outDeck,
                crossfaderPosition: currentCrossfaderPosition()
            )
        }

        let plan = try planner.plan(request)

        // Determine actual starting playhead. A requested trigger belongs only to the plan.
        let currentPos = currentPlayhead(for: request.outgoingTrack.deck)
        var sm = TransitionStateMachine(plan: plan)
        // Advance from actual playhead: emits commands ONLY when the scheduled start is due.
        // Validate the clock before taking ownership of routing or mutating service state.
        let initialCommands = try sm.advance(to: currentPos)

        executionGeneration &+= 1
        initialOutgoingRate = request.outgoingPlaybackRate
        planOutgoingRate = request.outgoingPlaybackRate
        initialIncomingTimePitch = deckGraph(for: plan.incomingDeck).timePitchParameters
        incomingRateTarget = nil
        incomingSlip = 0
        isCutStartSet = false
        autoPilotNotice = nil
        armedRequest = nil
        armedTriggerPosition = nil
        lastTickedPosition = currentPos

        recordDeckGenerations()

        // Capture initial crossfader position before opening crossfader weights
        initialCrossfaderPosition = currentCrossfaderPosition()

        // Open crossfader weights for both decks during transition so transition volume envelopes
        // are unattenuated without double attenuation or endpoint muting
        onAudioControlQueue {
            // Master-only mute must reach the graph before routing exposes an already-playing deck.
            // Cue monitoring remains pre-fader and continues unchanged until scheduled transport is due.
            deckGraph(for: plan.incomingDeck).volume = 0
            deckA.crossfaderWeight = 1.0
            deckB.crossfaderWeight = 1.0
        }

        activePlan = plan
        outgoingEQCeiling = (plan.outgoingDeck, deckGraph(for: plan.outgoingDeck).eqParameters)
        state = .inProgress(style: plan.style, progress: 0.0)
        self.stateMachine = sm

        executeCommands(initialCommands)

        if sm.isFinished {
            state = .completed
            stopDriver()
            let targetPos: Float = (plan.incomingDeck == .deckB) ? 1.0 : 0.0
            applyCrossfader(position: targetPos)
            initialCrossfaderPosition = nil
        } else {
            startDriver()
        }

        return initialCommands
    }

    /// Aborts an active transition immediately, restoring unity volume and clean DSP to outgoing deck
    /// and safely muting and stopping incoming deck.
    ///
    /// - Returns: Array of emergency recovery commands executed across the decks.
    @discardableResult
    public func cancelTransition() -> [TransitionCommand] {
        switch state {
        case .idle, .completed, .cancelled:
            return []
        case .armed, .inProgress:
            break
        }
        executionGeneration &+= 1
        stopDriver()
        autoPilotNotice = nil

        if case .armed = state {
            armedRequest = nil
            armedTriggerPosition = nil
            clearExecutionData()
            state = .idle
            return []
        }

        guard var sm = stateMachine else {
            state = .idle
            return []
        }

        let recoveryCommands = sm.cancel()
        stateMachine = sm
        state = .cancelled
        automationGate.setActive(true) // Keep manual EQ out until the recovery commands below have run.
        defer { automationGate.setActive(false) }

        let plan = activePlan
        activePlan = nil

        executeCommands(recoveryCommands)
        // Recovery commands reset to flat; give the DJ back the exact EQ the mix started with, boosts included.
        if let (deck, eq) = outgoingEQCeiling, deck == plan?.outgoingDeck {
            deckGraph(for: deck).eqParameters = eq
        }
        if let plan, let saved = initialIncomingTimePitch {
            deckGraph(for: plan.incomingDeck).timePitchParameters = saved
        }
        initialIncomingTimePitch = nil

        // Restore crossfader to initial pre-transition position
        if let initialPos = initialCrossfaderPosition {
            applyCrossfader(position: initialPos)
            initialCrossfaderPosition = nil
        } else if let plan {
            let fallbackPos: Float = (plan.outgoingDeck == .deckA) ? 0.0 : 1.0
            applyCrossfader(position: fallbackPos)
        }

        return recoveryCommands
    }

    // MARK: - AutoPilot Backend

    /// Arms backend AutoPilot to fire an automated transition automatically at outgoing track's mixOutCue.
    ///
    /// - Parameter request: Validated transition request.
    /// - Returns: Pre-calculated `TransitionPlan` that will execute once playhead reaches trigger position.
    /// - Throws: `TransitionExecutionServiceError` if tracks are invalid or playhead is already past trigger point.
    @discardableResult
    public func armAutoPilot(request: TransitionRequest) throws -> TransitionPlan {
        try onAudioControlQueue { try armAutoPilotOnControlQueue(request: request) }
    }

    private func armAutoPilotOnControlQueue(request: TransitionRequest) throws -> TransitionPlan {
        guard coordinator != nil else {
            throw TransitionExecutionServiceError.invalidRequest("Audio engine coordinator is no longer available.")
        }
        if case .inProgress = state {
            throw TransitionExecutionServiceError.transitionAlreadyInProgress
        }

        try validateLoadedTracks(for: request)

        let plan = try planner.plan(request)
        let trigger = request.triggerPositionSeconds ?? request.outgoingTrack.cueMarkers.mixOutCue

        let currentPos = currentPlayhead(for: request.outgoingTrack.deck)
        guard currentPos < (trigger - 1e-4) else {
            throw TransitionExecutionServiceError.playheadPastTrigger(current: currentPos, trigger: trigger)
        }

        // Commit the new armed lifecycle only after every validation succeeds.
        clearExecutionData()
        executionGeneration &+= 1
        initialOutgoingRate = request.outgoingPlaybackRate
        autoPilotNotice = nil
        // A cancelled or completed earlier fire must not block a deliberate re-arm of the same track.
        autoPilotFiredHistory = autoPilotFiredHistory.filter { $0.deck != request.outgoingTrack.deck }
        armedRequest = request
        armedTriggerPosition = trigger
        state = .armed(request: request, triggerPosition: trigger)

        recordDeckGenerations()
        startDriver()

        return plan
    }

    /// Disarms backend AutoPilot without affecting active playback.
    public func disableAutoPilot() {
        disableAutoPilot(reason: nil)
    }

    private func disableAutoPilot(reason: String?) {
        if case .armed = state {
            autoPilotNotice = reason
            executionGeneration &+= 1
            armedRequest = nil
            armedTriggerPosition = nil
            clearExecutionData()
            state = .idle
            stopDriver()
        }
    }

    private func clearExecutionData() {
        activePlan = nil
        stateMachine = nil
        lastTickedPosition = nil
        initialCrossfaderPosition = nil
        initialOutgoingRate = 1
        initialIncomingTimePitch = nil
        incomingRateTarget = nil
        isCutStartSet = false
        lastObservedDeckGeneration.removeAll(keepingCapacity: true)
    }

    // MARK: - Timeline Advancement & Deterministic Clock Driving

    /// Advances the transition execution timeline.
    ///
    /// - Parameter playheadSeconds: Optional explicit playhead timestamp along outgoing track timeline.
    ///   When omitted, queries real engine playhead from `DeckAudioGraph.currentMasterPlayheadSeconds()`.
    /// - Returns: Commands that became due and were executed during this tick.
    /// - Throws: `TransitionExecutionError` or `TransitionExecutionServiceError` on invalid clock progression.
    @discardableResult
    public func tick(playheadSeconds: Double? = nil) throws -> [TransitionCommand] {
        // Validate identities and dispatch due commands in one serialized control turn.
        // An external seek/reload cannot slip between the check and an owned scheduling update.
        try onAudioControlQueue { try tickOnControlQueue(playheadSeconds: playheadSeconds) }
    }

    private func tickOnControlQueue(playheadSeconds: Double?) throws -> [TransitionCommand] {
        guard coordinator != nil else { return cancelTransition() }
        switch state {
        case .idle, .completed, .cancelled:
            return []

        case .armed(let request, let triggerPosition):
            if isDeckInvalidated(deck: request.outgoingTrack.deck)
                || isDeckInvalidated(deck: request.incomingTrack.deck)
                || isRateInvalidated(deck: request.outgoingTrack.deck) {
                disableAutoPilot(reason: "Auto Mix cancelled: the tempo or a track changed. Set it again.")
                return []
            }

            let pos = playheadSeconds ?? currentPlayhead(for: request.outgoingTrack.deck)
            guard pos.isFinite && !pos.isNaN else {
                throw TransitionExecutionServiceError.nonFinitePlayhead(pos)
            }

            guard playheadSeconds != nil || isMasterEngineRunning() else { return [] }
            let playing = isPlaying(for: request.outgoingTrack.deck)
            guard playing else {
                // Outgoing deck is paused: wait safely, do not fire or restart accidentally
                return []
            }

            // A hard cut on the cue itself still needs time to set its start.
            var lead = 0.0
            if case .hardCutOnDrop = request.style { lead = Self.cutLead * Double(request.outgoingPlaybackRate) }
            if pos >= (triggerPosition - lead - 1e-4) {
                let deck = request.outgoingTrack.deck
                let deckGen = deckGeneration(for: deck)
                let key = AutoPilotFiredKey(deck: deck, generation: deckGen)
                guard !autoPilotFiredHistory.contains(key) else {
                    disableAutoPilot(reason: "Auto Mix already ran for this track. Set it again.")
                    return []
                }
                // One-shot AutoPilot fire!
                // Startup and history commit share this synchronous actor/control-queue turn.
                // If startup throws, preserve the armed state for driver error cleanup and allow a later retry.
                let commands = try startTransitionInternal(request: request)
                autoPilotFiredHistory.insert(key)
                return commands
            }
            return []

        case .inProgress(let style, _):
            guard var sm = stateMachine, let plan = activePlan else {
                return []
            }

            // A track change on either deck aborts the stale transition safely.
            if isDeckInvalidated(deck: plan.outgoingDeck) || isDeckInvalidated(deck: plan.incomingDeck) {
                return cancelTransition()
            }

            // DJ riding the outgoing pitch: keep the incoming deck tempo-matched instead of snapping the
            // mix back. A jump beyond the planner's tempo window still cancels.
            var followCommands: [TransitionCommand] = []
            let liveOutRate = deckGraph(for: plan.outgoingDeck).timePitchParameters.rate
            let drift = liveOutRate / initialOutgoingRate
            if abs(drift - 1) > 0.01 {
                let totalDrift = liveOutRate / planOutgoingRate
                guard drift.isFinite, totalDrift.isFinite,
                      abs(totalDrift - 1) <= Float(TransitionPlanner.maxTempoDifferential) else {
                    return cancelTransition()
                }
                let incoming = deckGraph(for: plan.incomingDeck).timePitchParameters
                followCommands = [.setRate(deck: plan.incomingDeck, rate: (incomingRateTarget ?? incoming.rate) * drift, keyLock: incoming.keyLockEnabled)]
                executeCommands(followCommands)
                initialOutgoingRate = liveOutRate
            }

            guard playheadSeconds != nil || isMasterEngineRunning() else { return [] }
            let playing = isPlaying(for: plan.outgoingDeck)
            let cutTime = plan.startTimestampSeconds + plan.durationSeconds
            // The outgoing track ended or was paused in the last moment of the cut: the incoming one is on.
            let isPastCut = isCutStartSet && !playing && (lastTickedPosition ?? 0) >= cutTime
            guard playing || playheadSeconds != nil || isPastCut else {
                if isCutStartSet, let incoming = concreteDeckGraph(for: plan.incomingDeck), let position = plan.incomingSeek {
                    incoming.prepareMasterPlayback(at: position) // Paused before the cut: take the start back.
                    lastObservedDeckGeneration[plan.incomingDeck] = deckGeneration(for: plan.incomingDeck)
                    isCutStartSet = false
                }
                // Outgoing deck is paused: pause timeline progression without advancing or restarting
                return []
            }

            let pos = isPastCut ? cutTime + Self.cutLead : playheadSeconds ?? currentPlayhead(for: plan.outgoingDeck)
            guard pos.isFinite && !pos.isNaN else {
                throw TransitionExecutionServiceError.nonFinitePlayhead(pos)
            }

            // In live unforced ticks, if playhead has not advanced past last ticked position, wait for next render buffer
            if playheadSeconds == nil, let last = lastTickedPosition, pos <= last {
                return []
            }

            setCutStartIfDue(plan: plan, position: pos)
            var duePosition = pos
            // A track that ends right at the cut has no clock left to wait for.
            if isCutStartSet, pos < trackDuration(for: plan.outgoingDeck) - 0.001 {
                duePosition = max(pos - Self.faderDelay * Double(liveOutRate), sm.lastPositionSeconds ?? -.infinity)
            }
            // Later tempo steps of the plan must keep following a pitch the DJ has moved since the start.
            let followed = initialOutgoingRate / planOutgoingRate
            var dueCommands = try sm.advance(to: duePosition).map { command -> TransitionCommand in
                guard case .beatSyncedBassSwap = plan.style, case .setRate(let deck, let rate, let keyLock) = command,
                      deck == plan.incomingDeck else { return command }
                return .setRate(deck: deck, rate: rate * followed, keyLock: keyLock)
            }
            if isCutStartSet { dueCommands.removeAll { $0.deck == plan.incomingDeck } }
            self.stateMachine = sm
            if let last = lastTickedPosition { holdIncomingTempo(plan: plan, elapsed: (pos - last) / Double(liveOutRate)) }
            lastTickedPosition = pos

            executeCommands(dueCommands)

            if sm.isFinished {
                state = .completed
                stopDriver()
                let targetPos: Float = (plan.incomingDeck == .deckB) ? 1.0 : 0.0
                applyCrossfader(position: targetPos)
                initialCrossfaderPosition = nil
            } else {
                state = .inProgress(style: style, progress: sm.progress)
            }

            return followCommands + dueCommands
        }
    }

    /// Convenience forwarder for deterministic tests to step the clock directly to a specific timestamp.
    @discardableResult
    public func advance(to playheadSeconds: Double) throws -> [TransitionCommand] {
        try tick(playheadSeconds: playheadSeconds)
    }

    /// The deck plays only whole tempo steps, up to 0.1 % off: 60 ms apart after 32 bars. Switching between
    /// the two nearest steps keeps the tracks within about 2 ms of the planned tempo.
    private func holdIncomingTempo(plan: TransitionPlan, elapsed: Double) {
        guard case .beatSyncedBassSwap = plan.style, let target = incomingRateTarget, elapsed > 0,
              isPlaying(for: plan.incomingDeck) else { return }
        let graph = deckGraph(for: plan.incomingDeck)
        incomingSlip += elapsed * Double(target - graph.timePitchParameters.rate)
        guard abs(incomingSlip) > 0.002 else { return }
        let steps = target / TimePitchParameters.rateStep
        let rate = (incomingSlip > 0 ? steps.rounded(.up) : steps.rounded(.down)) * TimePitchParameters.rateStep
        if rate != graph.timePitchParameters.rate { graph.timePitchParameters.rate = rate }
    }

    /// A hard cut enters at full volume, so its first beat must be neither late nor clipped: the start is
    /// set shortly before the cut, and the deck stays silent until then.
    private func setCutStartIfDue(plan: TransitionPlan, position: Double) {
        guard plan.isHardCut, !isCutStartSet, let seek = plan.incomingSeek,
              let incoming = concreteDeckGraph(for: plan.incomingDeck), let outgoing = concreteDeckGraph(for: plan.outgoingDeck) else { return }
        let cutTime = plan.startTimestampSeconds + plan.durationSeconds
        let rate = Double(outgoing.timePitchParameters.rate)
        guard ((DeckAudioGraph.shortestStartLead + 0.01) * rate...Self.cutLead * rate).contains(cutTime - position) else { return }
        executeCommands(plan.events.map(\.command).filter { command in
            guard command.deck == plan.incomingDeck else { return false }
            switch command {
            case .setRate, .setEQ, .setFilter: return true
            default: return false
            }
        })
        guard incoming.playMaster(alignedTo: outgoing, leaderPosition: cutTime, ownPosition: seek) else { return }
        incoming.volume = 1
        lastObservedDeckGeneration[plan.incomingDeck] = deckGeneration(for: plan.incomingDeck)
        isCutStartSet = true
    }

    /// Starts the incoming deck, still silent, exactly in place against the outgoing one. False: use a plain start.
    private func startOnBeat(_ deck: DeckIdentifier) -> Bool {
        guard let plan = activePlan, deck == plan.incomingDeck, !plan.isHardCut,
              let incoming = concreteDeckGraph(for: deck), let outgoing = concreteDeckGraph(for: plan.outgoingDeck),
              let position = plan.incomingSeek else { return false }
        return incoming.playMaster(alignedTo: outgoing, leaderPosition: plan.startTimestampSeconds, ownPosition: position)
    }

    // MARK: - Command Dispatch

    private func executeCommands(_ commands: [TransitionCommand]) {
        onAudioControlQueue {
            for command in commands {
                executeCommand(command)
            }
        }
    }

    private func executeCommand(_ command: TransitionCommand) {
        switch command {
        case .setVolume(let deck, let volume):
            deckGraph(for: deck).volume = volume

        case .setEQ(let deck, let eq):
            if let (ceilingDeck, ceiling) = outgoingEQCeiling, deck == ceilingDeck {
                deckGraph(for: deck).eqParameters = EQ3BandParameters(
                    lowGainDB: min(eq.lowGainDB, ceiling.lowGainDB),
                    midGainDB: min(eq.midGainDB, ceiling.midGainDB),
                    highGainDB: min(eq.highGainDB, ceiling.highGainDB))
            } else {
                deckGraph(for: deck).eqParameters = eq
            }

        case .setFilter(let deck, let filter):
            deckGraph(for: deck).filterParameters = filter

        case .setRate(let deck, let rate, let keyLock):
            if deck == activePlan?.incomingDeck { incomingRateTarget = rate }
            let currentPitch = deckGraph(for: deck).timePitchParameters.pitchCents
            deckGraph(for: deck).timePitchParameters = TimePitchParameters(
                rate: rate,
                pitchCents: currentPitch,
                keyLockEnabled: keyLock
            )

        case .setEcho(let deck, let enabled, let feedback, let mix):
            if let concrete = concreteDeckGraph(for: deck) {
                concrete.setEcho(enabled: enabled, feedback: feedback, mix: mix)
            }

        case .seek(let deck, let positionSeconds):
            if deck == activePlan?.incomingDeck, let graph = concreteDeckGraph(for: deck) {
                // Preparation must not consume source audio before the plan's scheduled play event.
                graph.prepareMasterPlayback(at: positionSeconds)
            } else {
                deckGraph(for: deck).seek(to: positionSeconds)
            }
            lastObservedDeckGeneration[deck] = deckGeneration(for: deck)

        case .play(let deck):
            if !startOnBeat(deck) { deckGraph(for: deck).play() }
            lastObservedDeckGeneration[deck] = deckGeneration(for: deck)

        case .pause(let deck):
            deckGraph(for: deck).pause()

        case .stop(let deck):
            if let concrete = concreteDeckGraph(for: deck) {
                concrete.stop()
            } else {
                deckGraph(for: deck).pause()
                deckGraph(for: deck).seek(to: 0.0)
            }
            lastObservedDeckGeneration[deck] = deckGeneration(for: deck)
        }
    }

    // MARK: - Validation & Helpers

    private func validateLoadedTracks(for request: TransitionRequest) throws {
        let outgoing = request.outgoingTrack
        let incoming = request.incomingTrack

        guard outgoing.deck != incoming.deck else {
            throw TransitionPlanningError.sameDeck(outgoing.deck)
        }

        let outDuration = trackDuration(for: outgoing.deck)
        guard outDuration > 0.0 && outDuration.isFinite else {
            throw TransitionExecutionServiceError.trackNotLoaded(outgoing.deck)
        }
        guard abs(outDuration - outgoing.duration) < 0.1 else {
            throw TransitionExecutionServiceError.trackMismatch(
                deck: outgoing.deck,
                expectedDuration: outgoing.duration,
                actualDuration: outDuration
            )
        }

        let inDuration = trackDuration(for: incoming.deck)
        guard inDuration > 0.0 && inDuration.isFinite else {
            throw TransitionExecutionServiceError.trackNotLoaded(incoming.deck)
        }
        guard abs(inDuration - incoming.duration) < 0.1 else {
            throw TransitionExecutionServiceError.trackMismatch(
                deck: incoming.deck,
                expectedDuration: incoming.duration,
                actualDuration: inDuration
            )
        }

        let liveOutRate = deckGraph(for: outgoing.deck).timePitchParameters.rate
        guard abs(liveOutRate - request.outgoingPlaybackRate) < 0.01 else {
            throw TransitionExecutionServiceError.rateMismatch(
                expected: request.outgoingPlaybackRate,
                actual: liveOutRate
            )
        }
    }

    private func deckGraph(for deck: DeckIdentifier) -> DeckAudioGraphContract {
        switch deck {
        case .deckA:
            return deckA
        case .deckB:
            return deckB
        }
    }

    private func concreteDeckGraph(for deck: DeckIdentifier) -> DeckAudioGraph? {
        deckGraph(for: deck) as? DeckAudioGraph
    }

    private func currentPlayhead(for deck: DeckIdentifier) -> Double {
        if let concrete = concreteDeckGraph(for: deck) {
            return onAudioControlQueue { concrete.currentMasterPlayheadSeconds() }
        }
        return 0.0
    }

    private func trackDuration(for deck: DeckIdentifier) -> Double {
        if let concrete = concreteDeckGraph(for: deck) {
            return concrete.trackDurationSeconds
        }
        return Double.infinity
    }

    private func isPlaying(for deck: DeckIdentifier) -> Bool {
        if let concrete = concreteDeckGraph(for: deck) {
            return concrete.isMasterPlaying
        }
        return true
    }

    private func deckGeneration(for deck: DeckIdentifier) -> UInt64 {
        if let concrete = concreteDeckGraph(for: deck) {
            return concrete.scheduleGeneration
        }
        return 0
    }

    private func recordDeckGenerations() {
        lastObservedDeckGeneration[.deckA] = deckGeneration(for: .deckA)
        lastObservedDeckGeneration[.deckB] = deckGeneration(for: .deckB)
    }

    private func isDeckInvalidated(deck: DeckIdentifier) -> Bool {
        guard let recorded = lastObservedDeckGeneration[deck] else { return false }
        return deckGeneration(for: deck) != recorded
    }

    private func isRateInvalidated(deck: DeckIdentifier) -> Bool {
        let liveRate = deckGraph(for: deck).timePitchParameters.rate
        return abs(liveRate - initialOutgoingRate) > 0.01
    }

    // MARK: - Crossfader Helpers

    private func currentCrossfaderPosition() -> Float {
        if let concrete = coordinator as? AudioEngineCoordinator {
            return concrete.crossfaderPosition
        }
        let weightA = deckA.crossfaderWeight
        let weightB = deckB.crossfaderWeight
        if weightA > 0.99 && weightB < 0.01 {
            return 0.0
        } else if weightB > 0.99 && weightA < 0.01 {
            return 1.0
        }
        return 0.5
    }

    private func applyCrossfader(position: Float) {
        onAudioControlQueue { applyCrossfaderOnControlQueue(position: position) }
    }

    private func applyCrossfaderOnControlQueue(position: Float) {
        if let concrete = coordinator as? AudioEngineCoordinator {
            concrete.setCrossfader(position: position)
        } else {
            let safePos = position.isFinite ? min(max(position, 0.0), 1.0) : 0.5
            let weightA: Float = safePos <= 0.5 ? 1.0 : (1.0 - safePos) * 2.0
            let weightB: Float = safePos >= 0.5 ? 1.0 : safePos * 2.0
            deckA.crossfaderWeight = weightA
            deckB.crossfaderWeight = weightB
        }
    }

    private func isMasterEngineRunning() -> Bool {
        if let concrete = coordinator as? AudioEngineCoordinator {
            return onAudioControlQueue { concrete.masterAudioEngine.isRunning }
        }
        return true
    }

    // MARK: - Driver Loop

    private func startDriver() {
        stopDriver()
        let generation = driverGeneration
        // Keep a sleeping driver while paused. Live ticks gate on engine state and never restart it.
        driverTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 20_000_000) // 20ms poll interval
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard await self.drive(generation: generation) else { return }
            }
        }
    }

    private func drive(generation: UInt64) -> Bool {
        guard generation == driverGeneration else { return false }
        guard coordinator != nil else {
            _ = cancelTransition()
            return false
        }
        do {
            _ = try tick()
        } catch {
            handleDriverError(error)
            return false
        }
        return generation == driverGeneration
    }

    private func onAudioControlQueue<T: Sendable>(_ body: () throws -> T) rethrows -> T {
        if let controlMonitor {
            return try controlMonitor.performOnControlQueue(body)
        }
        return try body()
    }

    private func handleDriverError(_ error: Error) {
        switch state {
        case .inProgress:
            _ = cancelTransition()
        case .armed:
            disableAutoPilot(reason: "AutoPilot could not start the transition: \(error.localizedDescription)")
        case .idle, .completed, .cancelled:
            break
        }
        driverErrorObserverForTesting?(error)
    }

    private func stopDriver() {
        driverGeneration &+= 1
        driverTask?.cancel()
        driverTask = nil
    }
}

private extension TransitionPlan {
    /// The incoming track starts only at the very end, at full volume.
    var isHardCut: Bool {
        events.contains { event in
            guard case .play(incomingDeck) = event.command else { return false }
            return event.timeOffsetSeconds >= durationSeconds - 1e-9
        }
    }

    var incomingSeek: Double? {
        events.lazy.compactMap { event -> Double? in
            if case .seek(incomingDeck, let position) = event.command { return position }
            return nil
        }.first
    }
}
