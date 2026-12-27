import PulseDeckCore
import SwiftUI

/// Tempo with − and + beside it. Hold a button to keep going; click the number to return to the original.
struct DeckTempoControl: View {
    @ObservedObject var appState: AppState
    let deck: DeckIdentifier
    let title: String
    let track: TrackCacheEntry
    let color: Color

    private var rate: Double { Double(appState.deckRate(deck)) }
    private var isChanged: Bool { abs(rate - 1) >= 0.0005 }
    private var change: String { isChanged ? String(format: "%+.1f%%", (rate - 1) * 100) : "0.0%" }
    private var label: String { track.bpm > 0 ? track.tempoLabel(rate: rate) : change }

    var body: some View {
        HStack(spacing: 2) {
            step(-1, symbol: "minus", name: "Slower")
            Button { appState.setDeckRate(1, deck: deck) } label: {
                Text(label)
                    .font(.system(size: 10.5, weight: .bold))
                    .monospacedDigit()
                    .underline(isChanged)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(color)
            }
            .buttonStyle(.plain)
            .allowsHitTesting(isChanged)
            .help(isChanged ? "\(change). Click for the original tempo." : "Original tempo")
            .accessibilityLabel("\(title) tempo")
            .accessibilityValue(isChanged && track.bpm > 0 ? "\(label), \(change)" : label)
            .accessibilityHint(isChanged ? "Returns to the original tempo" : "")
            .accessibilityIdentifier("deckTempo-\(deck.rawValue)")
            step(1, symbol: "plus", name: "Faster")
        }
        .disabled(appState.isTransitionBusy)
    }

    private func step(_ direction: Int, symbol: String, name: String) -> some View {
        Button { appState.nudgeDeckRate(deck, steps: direction) } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(DJTheme.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressableStyle(hoverFill: true))
        .buttonRepeatBehavior(.enabled)
        .help("\(name). Hold to keep going. The key stays the same.")
        .accessibilityLabel("\(title) \(name.lowercased())")
    }
}
