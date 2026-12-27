import Combine
import PulseDeckCore

/// What a running mix moves ten times a second. Kept out of `AppState`, where each step would redraw the whole
/// window, library included. Only the views that show these values observe it.
@MainActor
final class MixLevels: ObservableObject {
    @Published var progress = 0.0
    @Published var deckAEQ = EQ3BandParameters()
    @Published var deckBEQ = EQ3BandParameters()

    func update<Value: Equatable>(_ path: ReferenceWritableKeyPath<MixLevels, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
}
