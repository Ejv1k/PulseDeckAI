import SwiftUI

/// Shown while the library is read. macOS holds the read until its folder question is answered, and that window
/// can be on another screen, so a long wait says what to look for.
struct LibraryScanProgress: View {
    @State private var isTakingLong = false

    var body: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Loading your library…")
                .font(.system(size: 11))
                .foregroundColor(DJTheme.textSecondary)
            if isTakingLong {
                Text("If macOS asks to let PulseDeck AI open this folder, click Allow.")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DJTheme.textPrimary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            isTakingLong = true
        }
    }
}
