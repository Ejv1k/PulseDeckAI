import Foundation

/// Four strictly ordered and bounded cue markers for a track.
/// Contract: 0.0 <= startTrimCue <= vocalEntryCue <= mixOutCue <= endTrimCue <= duration
public struct CueMarkers: Codable, Sendable, Equatable {
    /// Timestamp in seconds where active audio starts (trims introductory silence or DJ clutter).
    public var startTrimCue: Double

    /// Timestamp in seconds where the first vocal segment begins.
    public var vocalEntryCue: Double

    /// Timestamp in seconds where the outro transition should begin mixing out.
    public var mixOutCue: Double

    /// Timestamp in seconds where active audio ends (trims trailing silence or dead air).
    public var endTrimCue: Double

    public init(
        startTrimCue: Double,
        vocalEntryCue: Double,
        mixOutCue: Double,
        endTrimCue: Double
    ) {
        self.startTrimCue = startTrimCue
        self.vocalEntryCue = vocalEntryCue
        self.mixOutCue = mixOutCue
        self.endTrimCue = endTrimCue
    }

    /// Verifies strict ordering and bounds against the track's total duration.
    public func isValid(forDuration duration: Double) -> Bool {
        guard duration.isFinite && duration >= 0 else { return false }
        guard startTrimCue.isFinite
                && vocalEntryCue.isFinite
                && mixOutCue.isFinite
                && endTrimCue.isFinite else {
            return false
        }
        return 0.0 <= startTrimCue
            && startTrimCue <= vocalEntryCue
            && vocalEntryCue <= mixOutCue
            && mixOutCue <= endTrimCue
            && endTrimCue <= duration
    }

    /// Clamps and orders cues safely to fit within track duration without inversion.
    /// Defensively guards against non-finite (NaN, Infinity) values.
    public func clamped(toDuration duration: Double) -> CueMarkers {
        guard duration.isFinite && duration >= 0.0 else {
            return self
        }
        let maxDur = duration
        let rawS = startTrimCue.isFinite ? startTrimCue : 0.0
        let rawV = vocalEntryCue.isFinite ? vocalEntryCue : 0.0
        let rawM = mixOutCue.isFinite ? mixOutCue : 0.0
        let rawE = endTrimCue.isFinite ? endTrimCue : 0.0

        let s = min(max(0.0, rawS), maxDur)
        let v = min(max(s, rawV), maxDur)
        let m = min(max(v, rawM), maxDur)
        let e = min(max(m, rawE), maxDur)
        return CueMarkers(startTrimCue: s, vocalEntryCue: v, mixOutCue: m, endTrimCue: e)
    }
}

/// Provenance metadata tracking manual adjustments made by a human DJ.
public struct ManualOverrides: Codable, Sendable, Equatable {
    /// True if the user manually adjusted any cue, BPM, key, or trim setting.
    public var isManual: Bool

    /// List of property names that have been manually overridden (e.g. ["cueMarkers", "bpm"]).
    public var overriddenFields: [String]

    /// ISO 8601 timestamp of the last manual change.
    public var updatedAt: String?

    /// Identifier of the DJ session or user making the change.
    public var author: String?

    /// Optional notes or rationale for the manual override.
    public var notes: String?

    public init(
        isManual: Bool = false,
        overriddenFields: [String] = [],
        updatedAt: String? = nil,
        author: String? = nil,
        notes: String? = nil
    ) {
        self.isManual = isManual
        self.overriddenFields = overriddenFields
        self.updatedAt = updatedAt
        self.author = author
        self.notes = notes
    }
}

/// Visual waveform downsampled peak data for rendering multi-band visualizers.
public struct WaveformMetadata: Codable, Sendable, Equatable {
    public let sampleCount: Int
    public let downsampleFactor: Int
    public let peakValues: [Float]
    public let lowBandPeaks: [Float]
    public let midBandPeaks: [Float]
    public let highBandPeaks: [Float]

    public init(
        sampleCount: Int,
        downsampleFactor: Int,
        peakValues: [Float],
        lowBandPeaks: [Float],
        midBandPeaks: [Float],
        highBandPeaks: [Float]
    ) {
        self.sampleCount = sampleCount
        self.downsampleFactor = downsampleFactor
        self.peakValues = peakValues
        self.lowBandPeaks = lowBandPeaks
        self.midBandPeaks = midBandPeaks
        self.highBandPeaks = highBandPeaks
    }
}

/// Detected beat grid timestamps and tempo timing.
public struct BeatGrid: Codable, Sendable, Equatable {
    public let firstBeatOffsetSeconds: Double
    public let beatIntervalSeconds: Double
    public let beatTimestamps: [Double]
    /// Detected bar starts (downbeats). Optional: older caches and the DSP analyzer omit it.
    public let downbeatTimestamps: [Double]?

    public init(
        firstBeatOffsetSeconds: Double,
        beatIntervalSeconds: Double,
        beatTimestamps: [Double],
        downbeatTimestamps: [Double]? = nil
    ) {
        self.firstBeatOffsetSeconds = firstBeatOffsetSeconds
        self.beatIntervalSeconds = beatIntervalSeconds
        self.beatTimestamps = beatTimestamps
        self.downbeatTimestamps = downbeatTimestamps
    }

    /// Bar starts: stored downbeats that sit on a beat (sorted, deduplicated), otherwise every
    /// 4th beat (assumes 4/4 from beat 0). Hand-edited or partial downbeats fall back safely.
    public var barTimestamps: [Double] {
        let beats = beatTimestamps.filter(\.isFinite).sorted()
        var beat = 0
        // Both lists are sorted, so one pass is enough: the mix countdown reads this while a track plays.
        let onBeat = Set(downbeatTimestamps ?? []).filter(\.isFinite).sorted().filter { downbeat in
            while beat < beats.count, beats[beat] < downbeat, abs(beats[beat] - downbeat) > 0.02 { beat += 1 }
            return beat < beats.count && abs(beats[beat] - downbeat) <= 0.02
        }
        if onBeat.count >= 2 { return onBeat }
        return stride(from: 0, to: beatTimestamps.count, by: 4).map { beatTimestamps[$0] }
    }

    /// 6/8 feel: most measured bars hold 6 beats, so the beat model counted eighth notes and the felt
    /// beat is every 3rd one. Needs 8+ bars of downbeats; one pass over both lists.
    /// shortcut: a 3/4 grid with a downbeat only every 2nd bar would also read as 6/8; add a
    /// beat-strength check if such tracks show up.
    public var isCompoundMeter: Bool {
        guard let raw = downbeatTimestamps else { return false }
        let downbeats = Set(raw.filter(\.isFinite)).sorted()
        guard downbeats.count >= 9 else { return false }
        var beatIndex = 0
        var sixBeatBars = 0
        for (start, end) in zip(downbeats, downbeats.dropFirst()) {
            while beatIndex < beatTimestamps.count, beatTimestamps[beatIndex] < start - 0.02 { beatIndex += 1 }
            var count = 0
            while beatIndex + count < beatTimestamps.count, beatTimestamps[beatIndex + count] < end - 0.02 { count += 1 }
            if count == 6 { sixBeatBars += 1 }
        }
        return sixBeatBars * 2 > downbeats.count - 1
    }
}

/// Structural musical section (Intro, Verse, Chorus, Breakdown, Drop, Outro).
public struct StructureSection: Codable, Sendable, Equatable {
    public let name: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let energyLevel: Double

    public init(name: String, startSeconds: Double, endSeconds: Double, energyLevel: Double) {
        self.name = name
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.energyLevel = energyLevel
    }
}

/// Vocal segment detection with boundary timestamps and confidence.
public struct VocalSegment: Codable, Sendable, Equatable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let confidence: Double

    public init(startSeconds: Double, endSeconds: Double, confidence: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.confidence = confidence
    }
}

/// High-level structure analysis comprising macro-sections and vocal activity.
public struct TrackStructure: Codable, Sendable, Equatable {
    public let sections: [StructureSection]
    public let vocalSegments: [VocalSegment]

    public init(sections: [StructureSection], vocalSegments: [VocalSegment]) {
        self.sections = sections
        self.vocalSegments = vocalSegments
    }
}

/// Complete cached analysis and metadata entry for a single audio track.
public struct TrackCacheEntry: Codable, Sendable, Equatable {
    /// Relative path within PulseDeck_Library (e.g. "00_Test_Tracks_Dev/song.mp3").
    public let relativePath: String

    /// Content fingerprint (e.g. SHA-256 or size+mtime hash) to detect file edits.
    public let fileFingerprint: String

    /// File size in bytes.
    public let fileSizeBytes: Int64

    /// ISO 8601 file modification timestamp.
    public let fileModificationTime: String

    /// Total audio duration in seconds.
    public let duration: Double

    /// Audio sample rate in Hz.
    public let sampleRate: Double

    /// Number of audio channels.
    public let channels: Int

    /// Audio bit depth (e.g. 16 or 24).
    public let bitDepth: Int

    /// Detected Beats Per Minute.
    public var bpm: Double

    /// Musical key in Camelot (e.g. "8A") or standard notation.
    public var musicalKey: String

    /// Detection confidence score (0.0 to 1.0).
    public let confidence: Double

    /// Downsampled multi-band waveform peaks.
    public let waveformMetadata: WaveformMetadata

    /// Beat grid positions.
    public let beatGrid: BeatGrid

    /// Macro song structure and vocal activity.
    public let structure: TrackStructure

    /// Four ordered cue markers.
    public var cueMarkers: CueMarkers

    /// When true, automated AI trim points are bypassed during playback.
    public var aiTrimBypass: Bool

    /// Provenance tracking manual DJ adjustments.
    public var manualOverrides: ManualOverrides

    /// Identifier of the DSP/AI analyzer version used.
    public let analyzerVersion: String

    /// ISO 8601 timestamp of analysis execution.
    public let analysisTimestamp: String

    public init(
        relativePath: String,
        fileFingerprint: String,
        fileSizeBytes: Int64,
        fileModificationTime: String,
        duration: Double,
        sampleRate: Double,
        channels: Int,
        bitDepth: Int,
        bpm: Double,
        musicalKey: String,
        confidence: Double,
        waveformMetadata: WaveformMetadata,
        beatGrid: BeatGrid,
        structure: TrackStructure,
        cueMarkers: CueMarkers,
        aiTrimBypass: Bool = false,
        manualOverrides: ManualOverrides = ManualOverrides(),
        analyzerVersion: String,
        analysisTimestamp: String
    ) {
        self.relativePath = relativePath
        self.fileFingerprint = fileFingerprint
        self.fileSizeBytes = fileSizeBytes
        self.fileModificationTime = fileModificationTime
        self.duration = duration
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitDepth = bitDepth
        self.bpm = bpm
        self.musicalKey = musicalKey
        self.confidence = confidence
        self.waveformMetadata = waveformMetadata
        self.beatGrid = beatGrid
        self.structure = structure
        self.cueMarkers = cueMarkers
        self.aiTrimBypass = aiTrimBypass
        self.manualOverrides = manualOverrides
        self.analyzerVersion = analyzerVersion
        self.analysisTimestamp = analysisTimestamp
    }

    /// Determines if the cache entry remains valid for the current file on disk and analyzer algorithm.
    public func isValid(currentFingerprint: String, targetAnalyzerVersion: String) -> Bool {
        return self.fileFingerprint == currentFingerprint
            && self.analyzerVersion == targetAnalyzerVersion
    }

    /// Merges new automated analysis results into this entry while strictly preserving manual DJ overrides.
    /// Contract: Automated analysis NEVER clobbers manual edits.
    public func mergingPreservingOverrides(with newAnalysis: TrackCacheEntry) -> TrackCacheEntry {
        guard self.manualOverrides.isManual else {
            return newAnalysis
        }

        // Fail merge and keep existing entry if new duration is invalid (NaN, infinite, or negative)
        guard newAnalysis.duration.isFinite && newAnalysis.duration >= 0.0 else {
            return self
        }

        // If manual cues are preserved and ANY cue is non-finite (NaN or infinite),
        // fail merge and keep existing entry without adopting new duration, fingerprint, or analyzerVersion
        if self.manualOverrides.overriddenFields.contains("cueMarkers") {
            let cues = self.cueMarkers
            if cues.startTrimCue.isNaN || !cues.startTrimCue.isFinite
                || cues.vocalEntryCue.isNaN || !cues.vocalEntryCue.isFinite
                || cues.mixOutCue.isNaN || !cues.mixOutCue.isFinite
                || cues.endTrimCue.isNaN || !cues.endTrimCue.isFinite {
                return self
            }
        }

        var merged = newAnalysis
        merged.manualOverrides = self.manualOverrides
        merged.aiTrimBypass = self.aiTrimBypass

        if self.manualOverrides.overriddenFields.contains("cueMarkers") {
            merged.cueMarkers = self.cueMarkers.clamped(toDuration: merged.duration)
        } else {
            // Ensure automated cues on the returned entry are ordered and bounded in [0, duration]
            merged.cueMarkers = newAnalysis.cueMarkers.clamped(toDuration: merged.duration)
        }

        if self.manualOverrides.overriddenFields.contains("bpm") {
            merged.bpm = self.bpm
        }
        if self.manualOverrides.overriddenFields.contains("musicalKey") {
            merged.musicalKey = self.musicalKey
        }

        return merged
    }

    /// Validates structural invariants for duration, confidence, and cue markers.
    public var isValid: Bool {
        guard duration.isFinite && duration >= 0.0 else {
            return false
        }
        guard confidence.isFinite && confidence >= 0.0 && confidence <= 1.0 else {
            return false
        }
        guard cueMarkers.isValid(forDuration: duration) else {
            return false
        }
        return true
    }
}

/// Domain-specific errors thrown during library cache schema validation.
public enum CacheValidationError: LocalizedError, Equatable {
    case unsupportedSchemaVersion(String)
    case emptyLibraryRoot
    case invalidDuration(track: String, duration: Double)
    case invalidConfidence(track: String, confidence: Double)
    case invalidCueMarkers(track: String, duration: Double)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported schema version: '\(version)' (expected '\(PulseDeckCoreConfig.cacheSchemaVersion)')"
        case .emptyLibraryRoot:
            return "Cache root missing or empty libraryRoot"
        case .invalidDuration(let track, let duration):
            return "Track '\(track)' duration must be non-negative and finite: \(duration)"
        case .invalidConfidence(let track, let confidence):
            return "Track '\(track)' confidence score must be between 0.0 and 1.0, got: \(confidence)"
        case .invalidCueMarkers(let track, let duration):
            return "Track '\(track)' cue markers violate ordering/bounds for duration \(duration)"
        }
    }
}

/// The root dictionary and metadata structure of `.pulsedeck_ai_cache.json`.
public struct PulseDeckLibraryCache: Codable, Sendable, Equatable {
    public enum CodingKeys: String, CodingKey {
        case schema = "$schema"
        case schemaVersion
        case generatedAt
        case libraryRoot
        case tracks
    }

    public var schema: String?
    public var schemaVersion: String
    public var generatedAt: String?
    public var libraryRoot: String
    public var tracks: [String: TrackCacheEntry]

    public init(
        schema: String? = "../docs/cache_schema_v1.json",
        schemaVersion: String = PulseDeckCoreConfig.cacheSchemaVersion,
        generatedAt: String? = nil,
        libraryRoot: String = PulseDeckCoreConfig.defaultLibraryFolderName,
        tracks: [String: TrackCacheEntry] = [:]
    ) {
        self.schema = schema
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.libraryRoot = libraryRoot
        self.tracks = tracks
    }

    /// Validates schema invariants with strict parity to the Python cache validator.
    /// Throws CacheValidationError if schemaVersion != 1.0.0, libraryRoot is empty,
    /// or any track fails duration, confidence, or cue marker bounds.
    public func validate() throws {
        guard schemaVersion == PulseDeckCoreConfig.cacheSchemaVersion else {
            throw CacheValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        guard !libraryRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CacheValidationError.emptyLibraryRoot
        }
        for (path, track) in tracks {
            try Self.validate(track: track, path: path)
        }
    }

    /// Validates one track entry's duration, confidence, and cue marker bounds.
    public static func validate(track: TrackCacheEntry, path: String) throws {
        guard track.duration.isFinite && track.duration >= 0.0 else {
            throw CacheValidationError.invalidDuration(track: path, duration: track.duration)
        }
        guard track.confidence.isFinite && track.confidence >= 0.0 && track.confidence <= 1.0 else {
            throw CacheValidationError.invalidConfidence(track: path, confidence: track.confidence)
        }
        guard track.cueMarkers.isValid(forDuration: track.duration) else {
            throw CacheValidationError.invalidCueMarkers(track: path, duration: track.duration)
        }
    }

    /// Convenience property returning true if the cache satisfies all schema and track bounds invariants.
    public var isValid: Bool {
        (try? validate()) != nil
    }
}

extension TrackCacheEntry {
    /// Tempo a listener feels: a third of the stored eighth-note BPM for 6/8 tracks. The stored `bpm`
    /// stays unchanged because it must keep matching the beat grid interval.
    public var displayBPM: Double { beatGrid.isCompoundMeter ? bpm / 3 : bpm }

    /// Stored (grid) beats in one bar: 6 eighth notes in 6/8, else 4.
    public var beatsPerBar: Double { beatGrid.isCompoundMeter ? 6 : 4 }

    /// "125.0 BPM", or "62.5 BPM · 6/8" for compound meter.
    public var tempoLabel: String { tempoLabel(rate: 1) }

    /// The same label for a deck playing faster or slower than recorded.
    public func tempoLabel(rate: Double) -> String {
        String(format: "%.1f BPM", displayBPM * rate) + (beatGrid.isCompoundMeter ? " · 6/8" : "")
    }
}
