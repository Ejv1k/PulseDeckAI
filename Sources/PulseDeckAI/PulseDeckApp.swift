import SwiftUI
import AppKit
import PulseDeckCore

/// A bare executable starts as a background process; macOS then lets other apps cover its window.
@MainActor
final class PulseDeckAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    let playbackActivity = PlaybackActivity()

    private var activityTimer: Timer?

    /// Re-checked every second rather than on play/pause only: a track that plays to its end stops
    /// the music without a pause event, and the check keeps working with the window closed.
    func startWatchingPlayback() {
        guard activityTimer == nil else { return }
        refreshPlaybackActivity()
        activityTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appState?.settleDecksThatPlayedToTheEnd()
                self?.refreshPlaybackActivity()
            }
        }
    }

    /// `startedPlaying` comes from the play/pause state, which is set before the engine catches up, so a
    /// fresh start holds at once; the 1 s check releases the hold once nothing is audible any more.
    func refreshPlaybackActivity(startedPlaying: Bool = false) {
        playbackActivity.update(isPlaying: startedPlaying || appState?.isMusicAudible == true)
    }

    /// Quitting mid-song means instant silence in the room, so ask first while music plays. Logout,
    /// restart and shutdown go through without a prompt so the Mac is never stuck behind a hidden alert.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = appState, state.isMusicAudible, !Self.isSystemShutdownQuit() else { return quitAfterSaving() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Music is playing. Quit anyway?"
        alert.informativeText = "The room goes silent as soon as PulseDeck AI quits."
        alert.addButton(withTitle: "Keep Playing")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertSecondButtonReturn ? quitAfterSaving() : .terminateCancel
    }

    /// A cue moved right before quitting is still being written; wait for it, then quit.
    func quitAfterSaving(
        reply: @escaping @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) }
    ) -> NSApplication.TerminateReply {
        guard let editor = appState?.waveformEditorModel, editor.isSaving else { return .terminateNow }
        Task {
            while editor.isSaving { await editor.waitForPendingSaves() }
            reply()
        }
        return .terminateLater
    }

    private static func isSystemShutdownQuit() -> Bool {
        guard let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown]
            .map { OSType($0) }.contains(reason)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Plain activate() does not take focus from the launching terminal; wait until the window exists.
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true) // deprecated, but the cooperative activate() cannot take focus from a terminal
            NSApp.windows.first { $0.canBecomeMain && $0.isVisible }?.makeKeyAndOrderFront(nil)
        }
    }
}

@main
public struct PulseDeckApp: App {
    @NSApplicationDelegateAdaptor(PulseDeckAppDelegate.self) private var delegate
    @StateObject private var appState = AppState()
    @StateObject private var projectorViewModel = ProjectorViewModel()
    @AppStorage("appearance") private var appearance = AppAppearance.system

    public init() {}

    @MainActor private static func confirmNewSet(_ state: AppState) {
        let alert = NSAlert()
        alert.messageText = "Start a new set?"
        alert.informativeText = "The list of tracks already played tonight is cleared. Export it first if you want to keep it. Up Next stays."
        alert.addButton(withTitle: "New Set")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { state.startNewSet() }
    }

    /// Shared by the actual startup/root-change hooks; never register an unresolved fallback with the media service.
    @MainActor
    static func updateProjectorLibrary(
        from appState: AppState, model: ProjectorViewModel,
        beforeDiscoveryForTesting: ((URL) -> Void)? = nil
    ) {
        guard let root = appState.resolvedLibraryRootURL else { return }
        beforeDiscoveryForTesting?(root)
        model.updateLibraryRoot(root)
    }

    public var body: some Scene {
        WindowGroup("PulseDeck AI") {
            ContentView()
                .environmentObject(appState)
                .environmentObject(projectorViewModel)
                .frame(minWidth: 1024, idealWidth: 1200, minHeight: 680, idealHeight: 760)
                .preferredColorScheme(appearance.colorScheme)
                .onChange(of: appearance, initial: true) { _, new in
                    NSApp.appearance = new.colorScheme.map { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) } ?? nil // Alerts and panels follow it too.
                }
                .onAppear {
                    delegate.appState = appState
                    delegate.startWatchingPlayback()
                    Self.updateProjectorLibrary(from: appState, model: projectorViewModel)
                }
                .onChange(of: appState.isDeckAPlaying || appState.isDeckBPlaying) { _, playing in
                    delegate.refreshPlaybackActivity(startedPlaying: playing) // Hold at once, not up to 1 s later.
                }
                .onChange(of: appState.resolvedLibraryRootURL) { _, _ in
                    Self.updateProjectorLibrary(from: appState, model: projectorViewModel)
                }
                .onKeyPress(phases: [.down, .repeat]) { press in
                    ProjectorKeyboardRouter.handleKeyPress(press, viewModel: projectorViewModel)
                }
                .sheet(isPresented: $projectorViewModel.isBannerEditorPresented) {
                    ProjectorBannerEditorView(viewModel: projectorViewModel, appState: appState)
                }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Library…") {
                    appState.openLibrary()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(!appState.canOpenLibrary)
                .help(appState.libraryLocationUnavailableReason ?? "Choose the library root containing crate subfolders")

                Button("Rescan Library") {
                    projectorViewModel.refreshLibrary(from: appState)
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(appState.isScanning)

                Button("Export Set List…") { appState.exportSetList() }
                    .disabled(appState.playLog.isEmpty)

                Button("New Set…") { Self.confirmNewSet(appState) }
                    .disabled(appState.playedTonight.isEmpty)
            }
            CommandGroup(before: .toolbar) {
                Menu("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
            }
            CommandGroup(after: .textEditing) {
                Button("Find Track…") {
                    NotificationCenter.default.post(name: .pulseDeckFocusSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandMenu("Playback") {
                // No bare-key menu shortcuts: menus would fire them while typing. The studio handles Space, A/B and T itself.
                ForEach([DeckIdentifier.deckA, .deckB], id: \.self) { deck in
                    let name = deck == .deckA ? "Deck A" : "Deck B"
                    let playing = deck == .deckA ? appState.isDeckAPlaying : appState.isDeckBPlaying
                    // Same as the deck's own button: focus follows, and automation owns transport while mixing.
                    Button(playing ? "Pause \(name)" : "Play \(name)") {
                        appState.focusMasterDeck(deck)
                        appState.toggleDeckPlay(deck: deck)
                    }
                    .disabled((deck == .deckA ? appState.deckATrack : appState.deckBTrack) == nil || appState.isTransitionBusy)
                }
                Divider()
                Button("Mix Now") { Task { await appState.executeTransition() } }
                    .disabled(!appState.transitionIsReady || appState.isTransitionBusy)
                Button(appState.isAutoPilotArmed ? "Cancel Auto Mix" : "Mix at Cue") { Task { await appState.toggleAutoPilot() } }
                    .disabled(!appState.isAutoPilotArmed && (appState.autoPilotReadinessMessage != nil || appState.isTransitionBusy))
                Divider()
                Toggle("Safety Lock", isOn: Binding(get: { appState.isMasterSafetyLockEnabled },
                                                    set: { appState.setMasterSafetyLockEnabled($0) }))
                Button("Toggle Talkover (T)") {
                    appState.toggleTalkover()
                }
            }
            CommandMenu("Soundboard") {
                // Pad names as on the pads; the F-keys work in the studio, not as menu shortcuts.
                ForEach(appState.soundboardPads) { pad in
                    Button("\(pad.title) (\(pad.keyLabel))") {
                        appState.triggerSoundboardPad(index: pad.index)
                    }
                }
                Divider()
                Button("Stop All Soundboard Pads") {
                    appState.stopAllSoundboardPads()
                }
            }
            CommandMenu("Projector") {
                Button(projectorViewModel.isWindowOpen ? "Close Projector Window" : "Open Projector Window") {
                    projectorViewModel.toggleWindow(appState: appState)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Button("Toggle Fullscreen") {
                    projectorViewModel.toggleFullscreen()
                }
                .keyboardShortcut("f", modifiers: [.command, .control])
                .disabled(!projectorViewModel.isWindowOpen)

                Divider()

                Button("Mode 1: Spectrum") {
                    projectorViewModel.setMode(.fftVisualizer)
                }

                Button("Mode 2: Photos & Videos") {
                    projectorViewModel.setMode(.mediaSlideshow)
                }

                Button("Mode 3: Now Playing") {
                    projectorViewModel.setMode(.nowPlaying)
                }

                Button("Mode 4: Blackout") {
                    projectorViewModel.setMode(.blackout)
                }

                Divider()

                Button("Next Media Slide") {
                    projectorViewModel.nextSlide()
                }
                .disabled(projectorViewModel.mediaService.items.isEmpty)

                Button("Previous Media Slide") {
                    projectorViewModel.previousSlide()
                }
                .disabled(projectorViewModel.mediaService.items.isEmpty)

                Divider()

                Button("Configure Event Banner...") {
                    projectorViewModel.isBannerEditorPresented = true
                }
            }
        }

        Settings {
            SettingsView(appState: appState)
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}
