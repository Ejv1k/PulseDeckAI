import SwiftUI
import PulseDeckCore

/// DJ-side control sheet for configuring the event banner, projector mode, and display settings.
///
/// Ensures editing controls never appear on the audience-facing projector screen.
public struct ProjectorBannerEditorView: View {
    @ObservedObject var viewModel: ProjectorViewModel
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public init(viewModel: ProjectorViewModel, appState: AppState) {
        self.viewModel = viewModel
        self.appState = appState
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Header
            HStack {
                Text("Projector")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(DJTheme.cue)
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.bottom, 4)

            // Mode Selector
            VStack(alignment: .leading, spacing: 8) {
                Text("Show")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(DJTheme.textMuted)

                HStack(spacing: 8) {
                    ForEach(ProjectorMode.allCases) { mode in
                        Button(action: {
                            viewModel.setMode(mode)
                        }) {
                            VStack(spacing: 4) {
                                Text(mode.keyLabel)
                                    .font(.system(size: 10, weight: .bold))
                                Text(mode.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(viewModel.currentMode == mode ? DJTheme.cardHeader : DJTheme.cardBackground)
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(viewModel.currentMode == mode ? DJTheme.cue : DJTheme.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Event Banner Text Editor
            VStack(alignment: .leading, spacing: 8) {
                Text("Event title")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(DJTheme.textMuted)

                TextField("Event, couple or venue name", text: $viewModel.eventBannerText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, weight: .medium))

                Text("Shown above the song in Now Playing.")
                    .font(.system(size: 11))
                    .foregroundColor(DJTheme.textMuted)
            }

            // Media Slideshow Controls
            VStack(alignment: .leading, spacing: 8) {
                Text("Photos and videos")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(DJTheme.textMuted)

                HStack(spacing: 12) {
                    Button("Previous") {
                        viewModel.previousSlide()
                    }
                    .disabled(viewModel.mediaService.items.isEmpty)

                    Button("Next") {
                        viewModel.nextSlide()
                    }
                    .disabled(viewModel.mediaService.items.isEmpty)

                    Button("Rescan") {
                        viewModel.rescanMedia()
                    }

                    Spacer()

                    Text("\(viewModel.mediaService.items.count) items")
                        .font(.system(size: 11))
                        .foregroundColor(DJTheme.textSecondary)
                }
            }

            Divider()
                .background(DJTheme.border)

            // Window Actions
            HStack(spacing: 12) {
                Button(viewModel.isWindowOpen ? "Close Projector Window" : "Open Projector Window") {
                    viewModel.toggleWindow(appState: appState)
                }

                Button("Toggle Fullscreen") {
                    viewModel.toggleFullscreen()
                }
                .disabled(!viewModel.isWindowOpen)

                Spacer()
            }
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 360)
        .background(DJTheme.background)
    }
}
