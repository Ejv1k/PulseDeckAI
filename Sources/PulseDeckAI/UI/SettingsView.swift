import SwiftUI
import PulseDeckCore

/// PulseDeck AI › Settings… (⌘,). Only what a new user on another Mac needs to set once.
struct SettingsView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        TabView {
            GeneralSettings(appState: appState)
                .tabItem { Label("General", systemImage: "gearshape") }
            AISettings()
                .tabItem { Label("AI", systemImage: "sparkles") }
        }
        .frame(width: 480)
        .padding(20)
    }
}

private struct GeneralSettings: View {
    @ObservedObject var appState: AppState
    @AppStorage("appearance") private var appearance = AppAppearance.system

    var body: some View {
        Form {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
            }

            LabeledContent("Music library") {
                HStack(spacing: 8) {
                    Text(appState.resolvedLibraryRootURL?.lastPathComponent ?? "Not chosen")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(appState.resolvedLibraryRootURL?.path(percentEncoded: false) ?? "")
                    Button("Choose…") { appState.openLibrary() }
                        .disabled(!appState.canOpenLibrary)
                }
            }
            Section {
                Toggle("Auto Gain", isOn: $appState.isAutoGainEnabled)
            } footer: {
                Text("Keeps every song at a steady volume.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct AISettings: View {
    private let keychain = GeminiKeychain()
    @State private var draft = ""
    @State private var hasKey = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if hasKey {
                    LabeledContent("Gemini API key") {
                        HStack {
                            Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(DJTheme.statusSuccess)
                            Button("Remove", role: .destructive) {
                                if keychain.delete() { hasKey = false; message = nil }
                            }
                        }
                    }
                } else {
                    SecureField("Gemini API key", text: $draft)
                        .onSubmit(save)
                    HStack {
                        Link("Get a free key in Google AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
                            .font(.caption)
                        Spacer()
                        Button("Save", action: save)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(DJTheme.statusError)
                }
            } footer: {
                Text("Optional. Without a key everything works offline. With one, PulseDeck can ask Gemini about track names, BPM and key; audio never leaves this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { hasKey = keychain.hasKey }
    }

    private func save() {
        if keychain.save(draft) {
            draft = ""
            hasKey = true
            message = nil
        } else {
            message = "Could not save the key to the Keychain."
        }
    }
}
