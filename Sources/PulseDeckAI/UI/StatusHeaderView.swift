import SwiftUI
import PulseDeckCore

/// Library status and actions in the window toolbar, as Mac apps do, instead of a custom header row.
/// The window title already names the app; this keeps the studio's vertical space for the decks.
public struct StatusHeaderView: ToolbarContent {
    let appState: AppState
    let rescanLibrary: () -> Void

    public init(appState: AppState, projectorViewModel: ProjectorViewModel) {
        self.appState = appState
        self.rescanLibrary = { projectorViewModel.refreshLibrary(from: appState) }
    }

    public var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            LibraryStatusChip(appState: appState)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            LibraryToolbarActions(appState: appState, rescanLibrary: rescanLibrary)
        }
    }
}

/// Toolbar content is not re-read on every state change, so the buttons observe the app state themselves.
private struct LibraryToolbarActions: View {
    @ObservedObject var appState: AppState
    let rescanLibrary: () -> Void

    var body: some View {
        Button(action: { appState.openLibrary() }) {
            Label("Open Library…", systemImage: "folder")
        }
        .disabled(!appState.canOpenLibrary)
        .help(appState.libraryLocationUnavailableReason ?? "Choose library root folder containing crates")

        Button(action: rescanLibrary) {
            Label(appState.isScanning ? "Scanning…" : "Rescan", systemImage: "arrow.clockwise")
        }
        .disabled(appState.isScanning)
        .help("Rescan the library for new tracks")
        .accessibilityHint("Scans library directory for new audio tracks and crates")
    }
}

/// Library name and the latest status line; a folder problem shows in place of the status.
private struct LibraryStatusChip: View {
    @ObservedObject var appState: AppState

    var body: some View {
        HStack(spacing: 6) {
            if let resolved = appState.resolvedLibraryRootURL {
                Text(resolved.lastPathComponent)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
            } else {
                Text("\(appState.libraryRootURL.lastPathComponent) (Unresolved)")
                    .fontWeight(.semibold)
                    .foregroundColor(DJTheme.statusWarning)
            }
            Text("·").foregroundStyle(.tertiary)
            if let error = appState.libraryLocationError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(DJTheme.statusWarning)
            } else {
                Text(appState.statusMessage).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: 520)
        .help(appState.libraryLocationError
            ?? appState.resolvedLibraryRootURL?.standardizedFileURL.path
            ?? "Unresolved library path: \(appState.libraryRootURL.standardizedFileURL.path). Use Open Library… to choose a folder.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let path = appState.libraryRootURL.standardizedFileURL.path
        let library = appState.resolvedLibraryRootURL != nil ? "Library directory: \(path)" : "Unresolved library directory: \(path)"
        return "\(library). Status: \(appState.libraryLocationError ?? appState.statusMessage)"
    }
}
