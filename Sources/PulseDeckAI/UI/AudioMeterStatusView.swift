import AppKit
import Combine
import PulseDeckCore
import SwiftUI

/// Minimal metering consumer. Polling belongs to the shared distributor; the bars only read its snapshots.
/// This view must not observe the distributor: 30 redraws a second would lay out the whole window each time.
public struct AudioMeterStatusView: View {
    @ObservedObject private var appState: AppState
    private let meters: AudioMeterSnapshotDistributor

    public init(appState: AppState) {
        self.appState = appState
        self.meters = .shared(for: appState)
    }

    public var body: some View {
        Group {
            if let error = appState.meteringErrorMessage {
                Text(error)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(DJTheme.textMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            } else {
                HStack(spacing: 16) {
                    meter("Speakers", symbol: "hifispeaker.fill", levels: meters.$master, color: DJTheme.master)
                    meter("Headphones", symbol: "headphones", levels: meters.$cue, color: DJTheme.cue)
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DJTheme.cardBackground)
            }
        }
        .task { await meters.observe() }
    }

    /// An icon instead of a word: the outputs are named right beside it, and a word wraps at 1024 pt.
    private func meter(
        _ title: String, symbol: String, levels: Published<AudioMeterSnapshot?>.Publisher, color: Color
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundColor(DJTheme.textMuted).accessibilityHidden(true)
            LevelBar(title: title, levels: levels, color: color)
                .frame(width: 80, height: 6)
                .clipShape(Capsule())
        }
        .help(title)
    }
}

private struct LevelBar: NSViewRepresentable {
    let title: String
    let levels: Published<AudioMeterSnapshot?>.Publisher
    let color: Color

    func makeNSView(context: Context) -> LevelBarView {
        let view = LevelBarView()
        view.fill = NSColor(color)
        view.track = NSColor(DJTheme.border)
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.levelIndicator)
        view.setAccessibilityLabel(title)
        view.subscription = levels.sink { [weak view] snapshot in view?.level = CGFloat(snapshot?.peak ?? 0) }
        return view
    }

    func updateNSView(_ view: LevelBarView, context: Context) {}
}

/// Redraws only itself, and only when the bar moves by a visible amount.
final class LevelBarView: NSView {
    var fill = NSColor.systemGreen
    var track = NSColor.separatorColor
    var subscription: AnyCancellable?
    private(set) var drawnLevel: CGFloat = 0

    var level: CGFloat = 0 {
        didSet {
            let shown = (min(max(level, 0), 1) * 160).rounded() / 160 // half a point of the 80 pt bar
            guard shown != drawnLevel else { return }
            drawnLevel = shown
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        track.setFill()
        bounds.fill()
        fill.setFill()
        NSRect(x: 0, y: 0, width: bounds.width * drawnLevel, height: bounds.height).fill()
    }

    override func accessibilityValue() -> Any? {
        drawnLevel > 0 ? "\(Int(drawnLevel * 100)) percent" : "Silent"
    }
}
