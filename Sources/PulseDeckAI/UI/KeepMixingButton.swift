import SwiftUI

/// Plays through Up Next without the DJ. Stays lit while it is on.
struct KeepMixingButton: View {
    @ObservedObject var appState: AppState

    var body: some View {
        let isOn = appState.keepsMixing
        Button {
            Task { await appState.toggleKeepMixing() }
        } label: {
            Label("Keep Mixing", systemImage: "infinity")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(isOn ? DJTheme.master : DJTheme.textPrimary)
                .padding(.horizontal, 8)
                .frame(minHeight: DJTheme.minTouchTarget)
                .background(isOn ? DJTheme.master.opacity(0.18) : DJTheme.cardHeader)
                .cornerRadius(DJTheme.controlRadius)
                .overlay(
                    RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                        .stroke(isOn ? DJTheme.master.opacity(0.8) : DJTheme.border.opacity(0.7), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressableStyle())
        .fixedSize()
        .help(isOn
            ? "Stop after this song"
            : "Play through Up Next by itself. Each song mixes in as the one before it ends, or right away if its cue has passed.")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
