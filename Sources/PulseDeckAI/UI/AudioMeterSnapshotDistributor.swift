import Foundation
import Combine
import PulseDeckCore

/// One UI-side polling owner per AppState. All visible consumers read the same immutable frame.
/// Neither subscribing nor reading a cached snapshot installs an audio tap.
@MainActor
public final class AudioMeterSnapshotDistributor: ObservableObject {
    private final class WeakEntry {
        weak var value: AudioMeterSnapshotDistributor?
        weak var appState: AppState?
        init(_ value: AudioMeterSnapshotDistributor, appState: AppState) {
            self.value = value
            self.appState = appState
        }
    }
    private static var instances: [ObjectIdentifier: WeakEntry] = [:]

    public static func shared(for appState: AppState) -> AudioMeterSnapshotDistributor {
        instances = instances.filter { $0.value.value != nil && $0.value.appState != nil }
        let key = ObjectIdentifier(appState)
        if let existing = instances[key]?.value { return existing }
        let distributor = AudioMeterSnapshotDistributor { [weak appState] role in
            appState?.meterSnapshot(for: role)
        }
        instances[key] = WeakEntry(distributor, appState: appState)
        return distributor
    }

    @Published public private(set) var master: AudioMeterSnapshot?
    @Published public private(set) var cue: AudioMeterSnapshot?
    private let readSnapshot: (AudioEngineRole) -> AudioMeterSnapshot?
    private var pollingTask: Task<Void, Never>?
    private var consumers = 0
    private var emptyPolls: [AudioEngineRole: Int] = [:]
    /// The tap delivers about every 100 ms and the UI polls at 30 Hz, so most polls are empty while music plays.
    static let emptyPollsBeforeClearing = 6

    // The reader is injectable for deterministic destructive-queue regression tests.
    init(readSnapshot: @escaping (AudioEngineRole) -> AudioMeterSnapshot?) {
        self.readSnapshot = readSnapshot
    }

    deinit { pollingTask?.cancel() }

    /// A view's cancellable task holds a subscription for its visible lifetime.
    public func observe() async {
        guard !Task.isCancelled else { return }
        consumers += 1
        if consumers == 1 {
            poll()
            pollingTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1.0 / 30.0)) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    self?.poll()
                }
            }
        }
        defer {
            consumers -= 1
            if consumers == 0 {
                pollingTask?.cancel()
                pollingTask = nil
                master = nil
                cue = nil
            }
        }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3600)) }
            catch { break } // View disappearance cancels the subscription.
        }
    }

    private func poll() {
        let latestMaster = latest(.master, current: master)
        let latestCue = latest(.cue, current: cue)
        if master != latestMaster { master = latestMaster }
        if cue != latestCue { cue = latestCue }
    }

    private func latest(_ role: AudioEngineRole, current: AudioMeterSnapshot?) -> AudioMeterSnapshot? {
        if let fresh = readSnapshot(role) {
            emptyPolls[role] = 0
            // Only the clock differs between two silent frames; publishing them would redraw the meters all evening.
            if fresh.peak == 0, let current, current.peak == 0 { return current }
            return fresh
        }
        emptyPolls[role, default: 0] += 1
        return emptyPolls[role, default: 0] < Self.emptyPollsBeforeClearing ? current : nil
    }
}
