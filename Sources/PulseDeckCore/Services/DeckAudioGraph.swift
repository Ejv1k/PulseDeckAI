import Foundation
import AVFoundation

/// Isolated single-deck playback graph conforming to `DeckAudioGraphContract`.
///
/// ## Graph Architecture & Isolation:
/// - Constructs two completely decoupled audio graphs on `masterEngine` and `cueEngine`.
/// - Never shares `AVAudioNode` instances across engines.
/// - Master Path: `masterPlayerNode -> masterTimePitchNode -> masterEQNode -> masterFilterNode -> masterFaderNode -> masterEngine.subMixer`
/// - Cue (PFL) Path: `cuePlayerNode -> cueTimePitchNode -> cueEQNode -> cueFilterNode -> cueFaderNode -> cueEngine.subMixer`
/// - Pre-Fader Listen (PFL): `masterFaderNode.outputVolume` is governed by channel `volume` and `crossfaderWeight`.
///   `cueFaderNode.outputVolume` is governed solely by `isCueActive`, completely unaffected by master faders.
/// - Independent Scrubbing: Headphone cue scrubbing controls `cuePlayerNode` with zero effect on live FOH playback.
/// - Serialized Control Plane: All player transport operations hop onto `OutputDeviceMonitor.controlQueue`
///   to prevent concurrent mutation during hotplug recovery.
public final class DeckAudioGraph: DeckAudioGraphContract, @unchecked Sendable {

    public let deckId: DeckIdentifier

    // Master Engine Graph Nodes
    public let masterPlayerNode: AVAudioPlayerNode
    public let masterTimePitchNode: AVAudioUnitTimePitch
    public let masterEQNode: AVAudioUnitEQ
    public let masterTalkoverEQNode: AVAudioUnitEQ
    public let masterFilterNode: AVAudioUnitEQ
    public let masterEchoNode: AVAudioUnitDelay
    public let masterFaderNode: AVAudioMixerNode

    // Cue Engine Graph Nodes (strictly separate instances)
    public let cuePlayerNode: AVAudioPlayerNode
    public let cueTimePitchNode: AVAudioUnitTimePitch
    public let cueEQNode: AVAudioUnitEQ
    public let cueFilterNode: AVAudioUnitEQ
    public let cueEchoNode: AVAudioUnitDelay
    public let cueFaderNode: AVAudioMixerNode

    private weak var masterEngine: OutputAudioEngine?
    private weak var cueEngine: OutputAudioEngine?
    private weak var monitor: OutputDeviceMonitor?

    /// Installed before test operations; pauses a selected gain application.
    var beforeMasterGainApplicationForTesting: (@Sendable () -> Void)?

    private let fallbackQueue = DispatchQueue(label: "com.pulsedeck.deckaudiograph.fallbackControl")
    private let fallbackQueueKey = DispatchSpecificKey<UInt8>()
    private static let fallbackQueueToken: UInt8 = 1
    private let stateLock = NSLock()

    // State Variables
    private var _volume: Float = 1.0
    private var _crossfaderWeight: Float = 1.0
    private var _talkoverVolumeMultiplier: Float = 1.0
    private var _talkoverEQGainDB: Float = 0.0
    private var _isCueActive: Bool = false
    private var _eqParameters = EQ3BandParameters()
    private var _trimGainDB: Float = 0
    private var _trimRampGeneration: UInt64 = 0
    /// Serial, so ramp steps run in order and at most one thread waits on the control queue.
    private let trimRampQueue = DispatchQueue(label: "com.pulsedeck.deckaudiograph.trimRamp", qos: .userInitiated)
    private var _filterParameters = ResonantFilterParameters()
    private var _timePitchParameters = TimePitchParameters()

    private var _masterAudioFile: AVAudioFile?
    private var _cueAudioFile: AVAudioFile?
    private var _loadedTrackURL: URL?
    private var _trackDurationSeconds: Double = 0.0
    private var _currentSeekPositionSeconds: Double = 0.0
    private var _cueSeekPositionSeconds: Double = 0.0
    private var _masterScheduleStartSeconds: Double = 0.0
    private var _cueScheduleStartSeconds: Double = 0.0
    private var _masterSegmentQueued: Bool = false
    private var _cueSegmentQueued: Bool = false
    private var _masterScheduleGeneration: UInt64 = 0
    private var _masterRecoveryGenerations: UInt64 = 0 // Bumps made by resumeAfterEngineRestart alone.
    private var _cueScheduleGeneration: UInt64 = 0
    // Last playhead read from a valid render time, per schedule. After the system stops the engine the
    // node has no render time, and the schedule origin alone would rewind the track.
    private var _lastMasterPlayhead: (generation: UInt64, seconds: Double)?
    private var _lastCuePlayhead: (generation: UInt64, seconds: Double)?

    private var _isMasterPlaying: Bool = false
    private var _isCuePlaying: Bool = false

    /// Observes the actual scheduled completion closures for deterministic delayed-callback tests.
    /// Install before transport calls; invoked only on the control queue when a monitor is present.
    var segmentCompletionObserverForTesting: (@Sendable (AudioEngineRole, @escaping @Sendable () -> Void) -> Void)?

    /// Independent audio file instance scheduled on the Master player.
    public var masterAudioFileForTesting: AVAudioFile? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _masterAudioFile
    }

    /// Independent audio file instance scheduled on the Cue player.
    public var cueAudioFileForTesting: AVAudioFile? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cueAudioFile
    }

    /// Starting playback time of the currently scheduled Master segment for testing verification.
    public var masterScheduleStartSecondsForTesting: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _masterScheduleStartSeconds
    }

    /// Starting playback time of the currently scheduled Cue segment for testing verification.
    public var cueScheduleStartSecondsForTesting: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cueScheduleStartSeconds
    }

    /// Loaded track file URL, if any.
    public var loadedTrackURL: URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _loadedTrackURL
    }

    /// Total audio file duration in seconds.
    public var trackDurationSeconds: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _trackDurationSeconds
    }

    /// True if the Master player node is currently rendering playback.
    public var isMasterPlaying: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isMasterPlaying
    }

    /// Playing and the scheduled audio has not run out: false once a track plays to its end, while
    /// `isMasterPlaying` still reports the transport as started.
    public var isMasterAudible: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isMasterPlaying && _masterSegmentQueued
    }

    /// Changes whenever the master schedule is replaced by a load, seek or play. Re-queuing the same audio
    /// after an engine restart does not count, so a running transition survives a device change.
    public var scheduleGeneration: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _masterScheduleGeneration &- _masterRecoveryGenerations
    }

    /// Current playhead position in seconds along the master player timeline.
    public var masterPlayheadSeconds: Double {
        currentMasterPlayheadSeconds()
    }

    /// Initializes a new dual-engine deck audio graph.
    ///
    /// - Parameters:
    ///   - deckId: Deck identifier (`.deckA` or `.deckB`).
    ///   - masterEngine: Master output audio engine.
    ///   - cueEngine: Cue headphones output audio engine.
    ///   - monitor: Output device monitor for serialized control mutations.
    public init(
        deckId: DeckIdentifier,
        masterEngine: OutputAudioEngine,
        cueEngine: OutputAudioEngine,
        monitor: OutputDeviceMonitor? = nil
    ) {
        self.deckId = deckId
        self.masterEngine = masterEngine
        self.cueEngine = cueEngine
        self.monitor = monitor

        // Instantiate Master Nodes
        self.masterPlayerNode = AVAudioPlayerNode()
        self.masterTimePitchNode = AVAudioUnitTimePitch()
        self.masterEQNode = AVAudioUnitEQ(numberOfBands: 3)
        self.masterTalkoverEQNode = AVAudioUnitEQ(numberOfBands: 1)
        self.masterFilterNode = AVAudioUnitEQ(numberOfBands: 1)
        self.masterEchoNode = AVAudioUnitDelay()
        self.masterFaderNode = AVAudioMixerNode()

        // Instantiate Cue Nodes
        self.cuePlayerNode = AVAudioPlayerNode()
        self.cueTimePitchNode = AVAudioUnitTimePitch()
        self.cueEQNode = AVAudioUnitEQ(numberOfBands: 3)
        self.cueFilterNode = AVAudioUnitEQ(numberOfBands: 1)
        self.cueEchoNode = AVAudioUnitDelay()
        self.cueFaderNode = AVAudioMixerNode()

        fallbackQueue.setSpecific(key: fallbackQueueKey, value: Self.fallbackQueueToken)
        setupGraphs()
    }

    private func setupGraphs() {
        guard let master = masterEngine, let cue = cueEngine else { return }

        // Setup Master Graph
        master.rawEngine.attach(masterPlayerNode)
        master.rawEngine.attach(masterTimePitchNode)
        master.rawEngine.attach(masterEQNode)
        master.rawEngine.attach(masterTalkoverEQNode)
        master.rawEngine.attach(masterFilterNode)
        master.rawEngine.attach(masterEchoNode)
        master.rawEngine.attach(masterFaderNode)

        master.rawEngine.connect(masterPlayerNode, to: masterTimePitchNode, format: nil)
        master.rawEngine.connect(masterTimePitchNode, to: masterEQNode, format: nil)
        master.rawEngine.connect(masterEQNode, to: masterTalkoverEQNode, format: nil)
        master.rawEngine.connect(masterTalkoverEQNode, to: masterFilterNode, format: nil)
        master.rawEngine.connect(masterFilterNode, to: masterEchoNode, format: nil)
        master.rawEngine.connect(masterEchoNode, to: masterFaderNode, format: nil)
        master.rawEngine.connect(masterFaderNode, to: master.subMixer, format: nil)

        // Setup Cue Graph
        cue.rawEngine.attach(cuePlayerNode)
        cue.rawEngine.attach(cueTimePitchNode)
        cue.rawEngine.attach(cueEQNode)
        cue.rawEngine.attach(cueFilterNode)
        cue.rawEngine.attach(cueEchoNode)
        cue.rawEngine.attach(cueFaderNode)

        cue.rawEngine.connect(cuePlayerNode, to: cueTimePitchNode, format: nil)
        cue.rawEngine.connect(cueTimePitchNode, to: cueEQNode, format: nil)
        cue.rawEngine.connect(cueEQNode, to: cueFilterNode, format: nil)
        cue.rawEngine.connect(cueFilterNode, to: cueEchoNode, format: nil)
        cue.rawEngine.connect(cueEchoNode, to: cueFaderNode, format: nil)
        cue.rawEngine.connect(cueFaderNode, to: cue.subMixer, format: nil)

        // Initialize EQ bands and echo defaults
        configureEQ(masterEQNode)
        configureTalkoverEQ(masterTalkoverEQNode)
        configureEQ(cueEQNode)
        configureEcho(masterEchoNode)
        configureEcho(cueEchoNode)

        // Initial volume states
        updateMasterFaderVolume()
        cueFaderNode.outputVolume = 0.0
    }

    private func configureTalkoverEQ(_ eq: AVAudioUnitEQ) {
        guard !eq.bands.isEmpty else { return }
        let band = eq.bands[0]
        band.filterType = .parametric
        band.frequency = TalkoverController.vocalPocketCenterHz
        band.bandwidth = TalkoverController.vocalPocketBandwidthOctaves
        band.gain = 0.0
        band.bypass = true
        eq.bypass = true
    }

    private func configureEcho(_ echo: AVAudioUnitDelay) {
        echo.bypass = true
        echo.wetDryMix = 0.0
        echo.delayTime = 0.375
        echo.feedback = 0.0
        echo.lowPassCutoff = 20000.0
    }

    private func configureEQ(_ eq: AVAudioUnitEQ) {
        guard eq.bands.count >= 3 else { return }
        // Band 0: Low Shelf @ 250 Hz
        eq.bands[0].filterType = .lowShelf
        eq.bands[0].frequency = 250.0
        eq.bands[0].gain = 0.0
        eq.bands[0].bypass = false

        // Band 1: Mid Parametric @ 1200 Hz, Q = 1.0
        eq.bands[1].filterType = .parametric
        eq.bands[1].frequency = 1200.0
        eq.bands[1].bandwidth = 1.0
        eq.bands[1].gain = 0.0
        eq.bands[1].bypass = false

        // Band 2: High Shelf @ 3500 Hz
        eq.bands[2].filterType = .highShelf
        eq.bands[2].frequency = 3500.0
        eq.bands[2].gain = 0.0
        eq.bands[2].bypass = false
    }

    // MARK: - DeckAudioGraphContract Properties

    public var volume: Float {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _volume
        }
        set {
            let clamped = newValue.isFinite ? min(max(newValue, 0.0), 1.0) : 0.0
            beforeMasterGainApplicationForTesting?()
            executeOnControlQueue {
                self.stateLock.lock()
                self._volume = clamped
                self.stateLock.unlock()
                self.updateMasterFaderVolume()
            }
        }
    }

    public var crossfaderWeight: Float {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _crossfaderWeight
        }
        set {
            let clamped = newValue.isFinite ? min(max(newValue, 0.0), 1.0) : 1.0
            beforeMasterGainApplicationForTesting?()
            executeOnControlQueue {
                self.stateLock.lock()
                self._crossfaderWeight = clamped
                self.stateLock.unlock()
                self.updateMasterFaderVolume()
            }
        }
    }

    /// Effective master gain computed as channel volume multiplied by crossfader weight and talkover multiplier.
    public var effectiveMasterGain: Float {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _volume * _crossfaderWeight * _talkoverVolumeMultiplier
    }

    /// Master-only talkover attenuation multiplier (1.0 = normal/unity, 0.15 = ducked).
    public var talkoverVolumeMultiplier: Float {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _talkoverVolumeMultiplier
        }
        set {
            let clamped = newValue.isFinite ? min(max(newValue, 0.0), 1.0) : 1.0
            beforeMasterGainApplicationForTesting?()
            executeOnControlQueue {
                self.stateLock.lock()
                self._talkoverVolumeMultiplier = clamped
                self.stateLock.unlock()
                self.updateMasterFaderVolume()
            }
        }
    }

    /// Master-only vocal-pocket EQ dip in dB (0.0 dB = neutral/bypassed, -4.0 dB = ducked).
    public var talkoverEQGainDB: Float {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _talkoverEQGainDB
        }
        set {
            let clamped = newValue.isFinite ? min(max(newValue, -24.0), 6.0) : 0.0
            executeOnControlQueue {
                self.stateLock.lock()
                self._talkoverEQGainDB = clamped
                self.stateLock.unlock()
                self.applyTalkoverEQ(clamped)
            }
        }
    }

    /// Applies Master-only talkover volume attenuation and vocal-pocket EQ dip simultaneously.
    public func applyTalkover(volumeMultiplier: Float, eqGainDB: Float) {
        let clampedMult = volumeMultiplier.isFinite ? min(max(volumeMultiplier, 0.0), 1.0) : 1.0
        let clampedGain = eqGainDB.isFinite ? min(max(eqGainDB, -24.0), 6.0) : 0.0
        beforeMasterGainApplicationForTesting?()
        executeOnControlQueue {
            self.stateLock.lock()
            self._talkoverVolumeMultiplier = clampedMult
            self._talkoverEQGainDB = clampedGain
            self.stateLock.unlock()

            self.updateMasterFaderVolume()
            self.applyTalkoverEQ(clampedGain)
        }
    }


    public var isCueActive: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isCueActive
        }
        set {
            executeOnControlQueue {
                self.stateLock.lock()
                self._isCueActive = newValue
                let isMasterPlaying = self._isMasterPlaying
                let cueFile = self._cueAudioFile
                self.stateLock.unlock()

                // Pre-fader listen toggle on cue engine
                self.cueFaderNode.outputVolume = newValue ? 1.0 : 0.0

                if newValue {
                    // Tap master playhead when engaging cue
                    let tapSeconds = self.currentMasterPlayheadSeconds()
                    if let cueFile {
                        self.invalidateSchedule(for: .cue)
                        self.cuePlayerNode.stop()
                        self.scheduleCueSegment(file: cueFile, startSeconds: tapSeconds)
                    }
                    if isMasterPlaying {
                        self.cuePlayerNode.play()
                    }
                } else {
                    self.cuePlayerNode.pause()
                }
            }
        }
    }

    public var eqParameters: EQ3BandParameters {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _eqParameters
        }
        set {
            let safeLow = newValue.lowGainDB.isFinite ? min(max(newValue.lowGainDB, -24.0), 6.0) : 0.0
            let safeMid = newValue.midGainDB.isFinite ? min(max(newValue.midGainDB, -24.0), 6.0) : 0.0
            let safeHigh = newValue.highGainDB.isFinite ? min(max(newValue.highGainDB, -24.0), 6.0) : 0.0
            let clamped = EQ3BandParameters(lowGainDB: safeLow, midGainDB: safeMid, highGainDB: safeHigh)

            stateLock.lock()
            _eqParameters = clamped
            stateLock.unlock()

            applyEQ(clamped, to: masterEQNode)
            applyEQ(clamped, to: cueEQNode)
        }
    }

    /// Channel trim (auto gain) in dB, applied on the EQ nodes' global gain so master and cue match.
    public var trimGainDB: Float {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _trimGainDB
        }
        set {
            executeOnControlQueue {
                self.stateLock.lock()
                self._trimRampGeneration &+= 1 // A direct set wins over any ramp in flight.
                self.stateLock.unlock()
                self.applyTrim(newValue)
            }
        }
    }

    private func applyTrim(_ value: Float) {
        let clamped = value.isFinite ? min(max(value, -24), 12) : 0
        stateLock.lock()
        _trimGainDB = clamped
        stateLock.unlock()
        masterEQNode.globalGain = clamped
        cueEQNode.globalGain = clamped
    }

    /// Moves the trim smoothly while the deck is audible (a jump mid-song is the very thing auto gain is
    /// meant to prevent); a silent deck takes the new value at once.
    public func rampTrimGain(to target: Float, duration: TimeInterval = 1.5) {
        let steps = 30
        stateLock.lock()
        _trimRampGeneration &+= 1
        let generation = _trimRampGeneration
        let start = _trimGainDB
        let audible = _isMasterPlaying || _isCuePlaying
        stateLock.unlock()
        guard audible, duration > 0, target.isFinite, abs(target - start) > 0.05 else {
            executeOnControlQueue { self.applyTrim(target) }
            return
        }
        for step in 1...steps {
            let fraction = Float(step) / Float(steps)
            let value = step == steps ? target : start + (target - start) * fraction // The last step lands exactly.
            trimRampQueue.asyncAfter(deadline: .now() + duration * Double(fraction)) { [weak self] in
                guard let self else { return }
                self.executeOnControlQueue {
                    self.stateLock.lock()
                    let current = self._trimRampGeneration == generation
                    self.stateLock.unlock()
                    guard current else { return }
                    self.applyTrim(value)
                }
            }
        }
    }

    public var filterParameters: ResonantFilterParameters {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _filterParameters
        }
        set {
            let safeSweep = newValue.sweep.isFinite ? min(max(newValue.sweep, -1.0), 1.0) : 0.0
            let safeResonance = newValue.resonance.isFinite ? min(max(newValue.resonance, 0.5), 5.0) : 1.0
            let clamped = ResonantFilterParameters(sweep: safeSweep, resonance: safeResonance)

            stateLock.lock()
            _filterParameters = clamped
            stateLock.unlock()

            applyFilter(clamped, to: masterFilterNode)
            applyFilter(clamped, to: cueFilterNode)
        }
    }

    public var timePitchParameters: TimePitchParameters {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _timePitchParameters
        }
        set {
            let safeRate = newValue.rate.isFinite ? TimePitchParameters.playableRate(min(max(newValue.rate, 0.05), 32.0)) : 1.0
            let safePitch = newValue.pitchCents.isFinite ? min(max(newValue.pitchCents, -2400.0), 2400.0) : 0.0
            let clamped = TimePitchParameters(rate: safeRate, pitchCents: safePitch, keyLockEnabled: newValue.keyLockEnabled)

            stateLock.lock()
            _timePitchParameters = clamped
            stateLock.unlock()

            applyTimePitch(clamped, to: masterTimePitchNode)
            applyTimePitch(clamped, to: cueTimePitchNode)
        }
    }

    // MARK: - Playback Operations

    public func loadTrack(url: URL) throws {
        // Open two distinct AVAudioFile handles from the URL to prevent cross-engine thread races.
        try loadTrack(masterFile: AVAudioFile(forReading: url), cueFile: AVAudioFile(forReading: url), url: url)
    }

    /// Installs handles opened elsewhere, so slow volumes never block the control queue.
    /// Master and cue must be distinct handles of the same file.
    public func loadTrack(masterFile: sending AVAudioFile, cueFile: sending AVAudioFile, url: URL) {
        // `sending` hands this graph sole ownership; the control queue becomes the only user.
        nonisolated(unsafe) let masterFile = masterFile
        nonisolated(unsafe) let cueFile = cueFile
        executeOnControlQueue {
            let sampleRate = masterFile.processingFormat.sampleRate
            let lengthFrames = masterFile.length
            let duration = sampleRate > 0.0 ? Double(lengthFrames) / sampleRate : 0.0

            // Stop players to clear queued segments from prior loads
            self.invalidateSchedule(for: .master)
            self.invalidateSchedule(for: .cue)
            self.masterPlayerNode.stop()
            self.cuePlayerNode.stop()

            self.stateLock.lock()
            self._masterAudioFile = masterFile
            self._cueAudioFile = cueFile
            self._loadedTrackURL = url
            self._trackDurationSeconds = duration
            self._currentSeekPositionSeconds = 0.0
            self._cueSeekPositionSeconds = 0.0
            self._masterScheduleStartSeconds = 0.0
            self._cueScheduleStartSeconds = 0.0
            self._masterSegmentQueued = false
            self._cueSegmentQueued = false
            self._isMasterPlaying = false
            self._isCuePlaying = false
            self.stateLock.unlock()

            self.scheduleMasterSegment(file: masterFile, startSeconds: 0.0)
            self.scheduleCueSegment(file: cueFile, startSeconds: 0.0)
        }
    }

    public func play() {
        executeOnControlQueue {
            self.stateLock.lock()
            self._isMasterPlaying = true
            let masterQueued = self._masterSegmentQueued
            let masterFile = self._masterAudioFile
            let duration = self._trackDurationSeconds
            self.stateLock.unlock()

            // If segment completed/nothing queued, reschedule from playhead (or 0.0 if at end)
            if !masterQueued, let masterFile {
                var playhead = self.currentMasterPlayheadSeconds()
                // Within the last quarter second counts as the end: replaying a few milliseconds would "end" at once.
                if playhead >= duration - 0.25 {
                    playhead = 0.0
                }
                // The node clock still counts the finished segment; stop() resets it to match the new start.
                self.invalidateSchedule(for: .master)
                self.masterPlayerNode.stop()
                self.scheduleMasterSegment(file: masterFile, startSeconds: playhead)
            }
            self.masterPlayerNode.play()
            self.startCueIfActive()
        }
    }

    /// Headphones follow the deck's start. Control queue only.
    private func startCueIfActive() {
        stateLock.lock()
        let cueActive = _isCueActive
        let cueQueued = _cueSegmentQueued
        let cueFile = _cueAudioFile
        let duration = _trackDurationSeconds
        stateLock.unlock()
        guard cueActive else { return }
        if !cueQueued, let cueFile {
            var playhead = currentCuePlayheadSeconds()
            if playhead >= duration {
                playhead = 0.0
            }
            invalidateSchedule(for: .cue)
            cuePlayerNode.stop()
            scheduleCueSegment(file: cueFile, startSeconds: playhead)
        }
        cuePlayerNode.play()
    }

    public func pause() {
        executeOnControlQueue {
            self.stateLock.lock()
            self._isMasterPlaying = false
            self.stateLock.unlock()

            self.masterPlayerNode.pause()
            self.cuePlayerNode.pause()
        }
    }

    public func stop() {
        executeOnControlQueue {
            self.pause()
            self.seek(to: 0.0)
        }
    }

    /// Prepares incoming master playback without advancing it or disturbing independent cue transport.
    /// The transition's scheduled play command owns when master playback resumes.
    func prepareMasterPlayback(at seconds: Double) {
        guard seconds.isFinite else { return }

        executeOnControlQueue {
            self.stateLock.lock()
            guard let masterFile = self._masterAudioFile else {
                self.stateLock.unlock()
                return
            }
            let clampedSeconds = min(max(seconds, 0.0), self._trackDurationSeconds)
            self._currentSeekPositionSeconds = clampedSeconds
            self._isMasterPlaying = false
            self.stateLock.unlock()

            self.invalidateSchedule(for: .master)
            self.masterPlayerNode.stop()
            self.scheduleMasterSegment(file: masterFile, startSeconds: clampedSeconds)
        }
    }

    /// Seconds needed to read the first buffers before an exact start.
    static let shortestStartLead = 0.04

    /// Starts this deck exactly where it belongs against a playing deck. A plain `play()` is heard 30-70 ms
    /// late, an audible flam in a beat-matched mix. Asked early enough, nothing is lost. Asked at the last
    /// moment, the start is set 80 ms ahead and this deck skips the part of its track that covers. Returns false when there is no live clock to follow.
    func playMaster(alignedTo leader: DeckAudioGraph, leaderPosition: Double, ownPosition: Double) -> Bool {
        executeOnControlQueue {
            guard let render = leader.masterPlayerNode.lastRenderTime, render.isHostTimeValid,
                  leader.isMasterPlaying,
                  let engine = masterPlayerNode.engine, engine.isRunning, !engine.isInManualRenderingMode else { return false }
            let leaderRate = Double(leader.timePitchParameters.rate)
            let untilDue = (leaderPosition - leader.currentMasterPlayheadSeconds()) / leaderRate
            let lead = untilDue >= Self.shortestStartLead ? untilDue : 0.08
            let start = AVAudioTime.seconds(forHostTime: render.hostTime) + lead
            let elapsed = lead - untilDue
            guard elapsed >= 0, elapsed < 1 else { return false }
            prepareMasterPlayback(at: ownPosition + elapsed * Double(timePitchParameters.rate))
            stateLock.lock()
            _isMasterPlaying = true
            stateLock.unlock()
            masterPlayerNode.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: start)))
            startCueIfActive()
            return true
        }
    }

    public func seek(to seconds: Double) {
        guard seconds.isFinite else { return }

        executeOnControlQueue {
            self.stateLock.lock()
            guard let masterFile = self._masterAudioFile, let cueFile = self._cueAudioFile else {
                self.stateLock.unlock()
                return
            }
            let clampedSeconds = min(max(seconds, 0.0), self._trackDurationSeconds)
            self._currentSeekPositionSeconds = clampedSeconds
            self._cueSeekPositionSeconds = clampedSeconds
            let wasMasterPlaying = self._isMasterPlaying
            let cueActive = self._isCueActive
            self.stateLock.unlock()

            self.invalidateSchedule(for: .master)
            self.masterPlayerNode.stop()
            self.scheduleMasterSegment(file: masterFile, startSeconds: clampedSeconds)
            if wasMasterPlaying {
                self.masterPlayerNode.play()
            }

            self.invalidateSchedule(for: .cue)
            self.cuePlayerNode.stop()
            self.scheduleCueSegment(file: cueFile, startSeconds: clampedSeconds)
            if wasMasterPlaying && cueActive {
                self.cuePlayerNode.play()
            }
        }
    }

    /// Re-queues audio after recovery restarted an engine the system had stopped. The stop reset the
    /// player node, so a deck that should be playing would otherwise stay silent at a frozen playhead.
    public func resumeAfterEngineRestart(role: AudioEngineRole) {
        executeOnControlQueue {
            self.stateLock.lock()
            let masterFile = self._masterAudioFile
            let cueFile = self._cueAudioFile
            let masterPlaying = self._isMasterPlaying
            let cuePlaying = self._isCuePlaying || (self._isMasterPlaying && self._isCueActive)
            let cueFollowsMaster = !self._isCuePlaying && self._isCueActive
            // A paused or pre-rolled deck still believes a segment is queued; the reset node has none.
            let masterQueued = self._masterSegmentQueued
            let cueQueued = self._cueSegmentQueued
            let duration = self._trackDurationSeconds
            self.stateLock.unlock()

            switch role {
            case .master:
                guard masterPlaying || masterQueued, let masterFile else { return }
                let playhead = self.currentMasterPlayheadSeconds()
                self.stateLock.lock()
                let generationBefore = self._masterScheduleGeneration
                self.stateLock.unlock()
                defer {
                    self.stateLock.lock()
                    self._masterRecoveryGenerations &+= self._masterScheduleGeneration &- generationBefore
                    self.stateLock.unlock()
                }
                self.invalidateSchedule(for: .master)
                self.masterPlayerNode.stop()
                guard playhead < duration else { return }
                self.scheduleMasterSegment(file: masterFile, startSeconds: playhead)
                if masterPlaying { self.masterPlayerNode.play() }
            case .cue:
                guard cuePlaying || cueQueued, let cueFile else { return }
                let playhead = cueFollowsMaster ? self.currentMasterPlayheadSeconds() : self.currentCuePlayheadSeconds()
                self.invalidateSchedule(for: .cue)
                self.cuePlayerNode.stop()
                guard playhead < duration else { return }
                self.scheduleCueSegment(file: cueFile, startSeconds: playhead)
                if cuePlaying { self.cuePlayerNode.play() }
            }
        }
    }

    // MARK: - Independent Cue Scrubbing (Zero Master FOH Effect)

    /// Scrubs the cue headphone preview independently without affecting master playback.
    public func seekCue(to seconds: Double) {
        guard seconds.isFinite else { return }

        executeOnControlQueue {
            self.stateLock.lock()
            guard let cueFile = self._cueAudioFile else {
                self.stateLock.unlock()
                return
            }
            let clampedSeconds = min(max(seconds, 0.0), self._trackDurationSeconds)
            self._cueSeekPositionSeconds = clampedSeconds
            let wasCuePlaying = self._isCuePlaying || (self._isMasterPlaying && self._isCueActive)
            self.stateLock.unlock()

            self.invalidateSchedule(for: .cue)
            self.cuePlayerNode.stop()
            self.scheduleCueSegment(file: cueFile, startSeconds: clampedSeconds)
            if wasCuePlaying {
                self.cuePlayerNode.play()
            }
        }
    }

    /// Plays cue preview independently in headphones.
    public func playCue() {
        executeOnControlQueue {
            self.stateLock.lock()
            self._isCuePlaying = true
            let cueQueued = self._cueSegmentQueued
            let cueFile = self._cueAudioFile
            let duration = self._trackDurationSeconds
            self.stateLock.unlock()

            if !cueQueued, let cueFile {
                var playhead = self.currentCuePlayheadSeconds()
                if playhead >= duration {
                    playhead = 0.0
                }
                self.invalidateSchedule(for: .cue)
                self.cuePlayerNode.stop()
                self.scheduleCueSegment(file: cueFile, startSeconds: playhead)
            }
            self.cuePlayerNode.play()
        }
    }

    /// Pauses cue preview independently in headphones.
    public func pauseCue() {
        executeOnControlQueue {
            self.stateLock.lock()
            self._isCuePlaying = false
            self.stateLock.unlock()

            self.cuePlayerNode.pause()
        }
    }

    /// Sets echo effect parameters on master and cue engines.
    public func setEcho(enabled: Bool, feedback: Float, mix: Float) {
        let safeFeedback: Float
        if feedback.isFinite {
            safeFeedback = min(max(feedback * 100.0, -100.0), 100.0)
        } else {
            safeFeedback = 0.0
        }

        let safeMix: Float
        if mix.isFinite {
            safeMix = min(max(mix * 100.0, 0.0), 100.0)
        } else {
            safeMix = 0.0
        }

        executeOnControlQueue {
            if enabled && safeMix > 0.0 {
                self.masterEchoNode.delayTime = 0.375
                self.masterEchoNode.lowPassCutoff = 20000.0
                self.masterEchoNode.feedback = safeFeedback
                self.masterEchoNode.wetDryMix = safeMix
                self.masterEchoNode.bypass = false

                self.cueEchoNode.delayTime = 0.375
                self.cueEchoNode.lowPassCutoff = 20000.0
                self.cueEchoNode.feedback = safeFeedback
                self.cueEchoNode.wetDryMix = safeMix
                self.cueEchoNode.bypass = false
            } else {
                self.masterEchoNode.bypass = true
                self.masterEchoNode.wetDryMix = 0.0
                self.masterEchoNode.feedback = 0.0

                self.cueEchoNode.bypass = true
                self.cueEchoNode.wetDryMix = 0.0
                self.cueEchoNode.feedback = 0.0
            }
        }
    }

    // MARK: - DSP & Routing Helpers

    public func currentMasterPlayheadSeconds() -> Double {
        stateLock.lock()
        let scheduledStart = _masterScheduleStartSeconds
        let duration = _trackDurationSeconds
        let generation = _masterScheduleGeneration
        let cached = _lastMasterPlayhead
        stateLock.unlock()

        if let nodeTime = masterPlayerNode.lastRenderTime,
           (nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid),
           let playerTime = masterPlayerNode.playerTime(forNodeTime: nodeTime) {
            let sampleRate = playerTime.sampleRate
            if sampleRate > 0.0 {
                let elapsed = Double(playerTime.sampleTime) / sampleRate
                let current = scheduledStart + elapsed
                let clamped = duration > 0.0 ? min(max(current, 0.0), duration) : max(current, 0.0)
                stateLock.lock()
                if _masterScheduleGeneration == generation { _lastMasterPlayhead = (generation, clamped) }
                stateLock.unlock()
                return clamped
            }
        }
        if let cached, cached.generation == generation { return cached.seconds }
        return scheduledStart
    }

    private func currentCuePlayheadSeconds() -> Double {
        stateLock.lock()
        let scheduledStart = _cueScheduleStartSeconds
        let duration = _trackDurationSeconds
        let generation = _cueScheduleGeneration
        let cached = _lastCuePlayhead
        stateLock.unlock()

        if let nodeTime = cuePlayerNode.lastRenderTime,
           (nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid),
           let playerTime = cuePlayerNode.playerTime(forNodeTime: nodeTime) {
            let sampleRate = playerTime.sampleRate
            if sampleRate > 0.0 {
                let elapsed = Double(playerTime.sampleTime) / sampleRate
                let current = scheduledStart + elapsed
                let clamped = duration > 0.0 ? min(max(current, 0.0), duration) : max(current, 0.0)
                stateLock.lock()
                if _cueScheduleGeneration == generation { _lastCuePlayhead = (generation, clamped) }
                stateLock.unlock()
                return clamped
            }
        }
        if let cached, cached.generation == generation { return cached.seconds }
        return scheduledStart
    }

    /// Initialization is unpublished; subsequent gain reads and node writes share the control queue.
    private func updateMasterFaderVolume() {
        stateLock.lock()
        let eff = _volume * _crossfaderWeight * _talkoverVolumeMultiplier
        stateLock.unlock()
        masterFaderNode.outputVolume = eff
    }

    private func applyTalkoverEQ(_ gainDB: Float) {
        guard !masterTalkoverEQNode.bands.isEmpty else { return }
        let isNeutral = abs(gainDB) < 0.001
        masterTalkoverEQNode.bands[0].gain = gainDB
        masterTalkoverEQNode.bands[0].bypass = isNeutral
        masterTalkoverEQNode.bypass = isNeutral
    }

    private func applyEQ(_ params: EQ3BandParameters, to eq: AVAudioUnitEQ) {
        guard eq.bands.count >= 3 else { return }
        eq.bands[0].gain = params.lowGainDB
        eq.bands[1].gain = params.midGainDB
        eq.bands[2].gain = params.highGainDB
    }

    private func applyFilter(_ params: ResonantFilterParameters, to filter: AVAudioUnitEQ) {
        guard !filter.bands.isEmpty else { return }
        let band = filter.bands[0]

        if params.sweep == 0.0 {
            band.bypass = true
            filter.bypass = true
        } else if params.sweep < 0.0 {
            // Resonant Low-Pass Filter: sweeps downward from 20 kHz to 100 Hz
            band.bypass = false
            filter.bypass = false
            band.filterType = .resonantLowPass
            let ratio = 1.0 + Double(params.sweep) // 1.0 at sweep=0, 0.0 at sweep=-1.0
            let freq = pow(10.0, log10(100.0) + ratio * (log10(20000.0) - log10(100.0)))
            band.frequency = Float(freq)
            band.bandwidth = params.resonance
        } else {
            // Resonant High-Pass Filter: sweeps upward from 20 Hz to 10 kHz
            band.bypass = false
            filter.bypass = false
            band.filterType = .resonantHighPass
            let ratio = Double(params.sweep) // 0.0 at sweep=0, 1.0 at sweep=+1.0
            let freq = pow(10.0, log10(20.0) + ratio * (log10(10000.0) - log10(20.0)))
            band.frequency = Float(freq)
            band.bandwidth = params.resonance
        }
    }

    private func applyTimePitch(_ params: TimePitchParameters, to timePitch: AVAudioUnitTimePitch) {
        timePitch.rate = params.rate
        // Key-lock: pitch locked to original musical key (0.0 cents) when enabled
        timePitch.pitch = params.keyLockEnabled ? 0.0 : params.pitchCents
    }

    private func scheduleMasterSegment(file: AVAudioFile, startSeconds: Double) {
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0.0 else { return }

        let startFrame = AVAudioFramePosition(startSeconds * sampleRate)
        guard startFrame < file.length else { return }

        let frameCount = AVAudioFrameCount(file.length - startFrame)

        stateLock.lock()
        _masterScheduleGeneration &+= 1
        let generation = _masterScheduleGeneration
        _masterScheduleStartSeconds = startSeconds
        _masterSegmentQueued = true
        stateLock.unlock()

        let completion: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            guard self._masterScheduleGeneration == generation else { return }
            self._masterSegmentQueued = false
        }
        masterPlayerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil,
            completionHandler: completion
        )
        segmentCompletionObserverForTesting?(.master, completion)
    }

    private func scheduleCueSegment(file: AVAudioFile, startSeconds: Double) {
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0.0 else { return }

        let startFrame = AVAudioFramePosition(startSeconds * sampleRate)
        guard startFrame < file.length else { return }

        let frameCount = AVAudioFrameCount(file.length - startFrame)

        stateLock.lock()
        _cueScheduleGeneration &+= 1
        let generation = _cueScheduleGeneration
        _cueScheduleStartSeconds = startSeconds
        _cueSegmentQueued = true
        stateLock.unlock()

        let completion: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            guard self._cueScheduleGeneration == generation else { return }
            self._cueSegmentQueued = false
        }
        cuePlayerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil,
            completionHandler: completion
        )
        segmentCompletionObserverForTesting?(.cue, completion)
    }

    /// Invalidate before stopping: AVAudioPlayerNode may deliver a stopped segment's completion later.
    private func invalidateSchedule(for role: AudioEngineRole) {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch role {
        case .master:
            _masterScheduleGeneration &+= 1
            _masterSegmentQueued = false
        case .cue:
            _cueScheduleGeneration &+= 1
            _cueSegmentQueued = false
        }
    }

    private func executeOnControlQueue<T: Sendable>(_ block: @Sendable () throws -> T) rethrows -> T {
        if let monitor {
            return try monitor.performOnControlQueue(block)
        } else {
            if DispatchQueue.getSpecific(key: fallbackQueueKey) == Self.fallbackQueueToken {
                return try block()
            }
            return try fallbackQueue.sync(execute: block)
        }
    }
}
