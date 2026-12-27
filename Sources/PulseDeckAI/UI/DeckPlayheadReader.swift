import SwiftUI

/// Gives its content the deck's playhead and refreshes it twice a second while the deck plays.
/// Not a TimelineView: that kept the whole window updating every frame and cost a third of a CPU core.
struct DeckPlayheadReader<Content: View>: View {
    let isPlaying: Bool
    let playhead: () -> Double
    @ViewBuilder let content: (Double) -> Content
    @State private var shownHalfSecond = 0

    var body: some View {
        let _ = shownHalfSecond // Reading it is what makes a new half second redraw the content.
        content(playhead())
            .task(id: isPlaying) {
                while isPlaying, !Task.isCancelled {
                    let halfSecond = Int(playhead() * 2)
                    if halfSecond != shownHalfSecond { shownHalfSecond = halfSecond }
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
            }
    }
}
