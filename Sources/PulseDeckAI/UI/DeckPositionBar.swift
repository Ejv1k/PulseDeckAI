import PulseDeckCore
import SwiftUI

/// Where the deck is in its track; drag or click to jump. The jump happens once, on release,
/// so dragging never stutters the audio.
struct DeckPositionBar: View {
    let appState: AppState
    let deck: DeckIdentifier
    let title: String
    let duration: Double
    let isPlaying: Bool
    let isLocked: Bool
    let color: Color
    @State private var dragTarget: Double?
    @State private var isDragging = false

    /// Stops short of the end: a jump onto the last frame would leave a playing deck with nothing to play.
    static func lastPosition(duration: Double) -> Double { max(duration - 0.5, 0.001) }

    static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    var body: some View {
        // The playhead is read on demand, like the clock above it.
        TimelineView(.animation(minimumInterval: 0.25, paused: !isPlaying)) { _ in
            let last = Self.lastPosition(duration: duration)
            let position = min(max(dragTarget ?? appState.deckPlayheadSeconds(deck) ?? 0, 0), last)
            HStack(spacing: 8) {
                Slider(
                    value: Binding(get: { position }, set: { target in
                        // VoiceOver steps arrive without a drag.
                        if isDragging { dragTarget = target } else { jump(to: target) }
                    }),
                    in: 0...last,
                    onEditingChanged: { editing in
                        isDragging = editing
                        if !editing, let target = dragTarget { jump(to: target) }
                    }
                )
                .controlSize(.mini)
                .tint(color)
                .accessibilityLabel("\(title) position")
                .accessibilityValue(Self.clock(position))
                .accessibilityIdentifier("deckPosition-\(deck.rawValue)")

                Text(Self.clock(position))
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundColor(DJTheme.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: DJTheme.minTouchTarget)
        .disabled(isLocked)
        .help(isLocked ? "This deck is on air. Turn Safety Lock off to jump in the track." : "Drag to jump in the track")
    }

    private func jump(to seconds: Double) {
        dragTarget = nil
        appState.focusMasterDeck(deck)
        appState.seekDeck(deck: deck, to: seconds)
    }
}
