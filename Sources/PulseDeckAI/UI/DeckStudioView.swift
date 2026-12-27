import SwiftUI
import AppKit
import PulseDeckCore

/// Dual-deck studio playback, transport, and crossfader control view.
@MainActor
public struct DeckStudioView: View {
    @ObservedObject var appState: AppState
    @StateObject private var safetyKeyboard: MasterSafetyLockKeyboardRouter
    @FocusState private var isStudioFocused: Bool
    @AppStorage("studio.soundboardExpanded") private var isSoundboardExpanded: Bool = false

    public init(appState: AppState) {
        self.appState = appState
        _safetyKeyboard = StateObject(wrappedValue: MasterSafetyLockKeyboardRouter(appState: appState))
    }

    public var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                deckPanel(
                    deck: .deckA,
                    title: "DECK A",
                    color: DJTheme.deckA,
                    track: appState.deckATrack,
                    isPlaying: appState.isDeckAPlaying,
                    isCueActive: appState.isDeckACueActive
                )

                // Center Crossfader Mixer Strip
                centerMixerStrip()
                    .frame(width: 140)

                deckPanel(
                    deck: .deckB,
                    title: "DECK B",
                    color: DJTheme.deckB,
                    track: appState.deckBTrack,
                    isPlaying: appState.isDeckBPlaying,
                    isCueActive: appState.isDeckBCueActive
                )
            }

            transitionControls()
                .task(id: appState.isDeckAPlaying || appState.isDeckBPlaying) {
                    while appState.isDeckAPlaying || appState.isDeckBPlaying {
                        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                        appState.refreshMixReadiness()
                    }
                }

            if let message = appState.masterSafetyLockMessage {
                Text(message)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DJTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("masterSafetyLockFeedback")
            }

            soundboardSection()
        }
        .background(MasterSafetyLockKeyboardBridge(router: safetyKeyboard))
        .focusable()
        .focusEffectDisabled() // The ring is redrawn on every frame while playing and cost about half of the render time.
        .focused($isStudioFocused)
        .overlay { // Static focus cue; it changes only when focus moves, unlike the system ring.
            RoundedRectangle(cornerRadius: DJTheme.cardRadius)
                .stroke(DJTheme.textAccent.opacity(0.6), lineWidth: 1)
                .opacity(isStudioFocused ? 1 : 0)
                .allowsHitTesting(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pulseDeckFocusStudio)) { _ in isStudioFocused = true }
        .onKeyPress(phases: [.down, .repeat]) { press in
            if isStudioFocused, case .handled = safetyKeyboard.handleStudioKeyPress(press) {
                return .handled
            }
            return SoundboardKeyboardRouter.handleKeyPress(press, appState: appState)
        }
    }

    /// Large clock: "-2:31" left once the track has started (playing or paused), the length before that.
    private func deckClock(track: TrackCacheEntry, playhead: Double, isPlaying: Bool, rate: Double) -> some View {
        let started = isPlaying || playhead > 0.5
        let seconds = Int((max(0, started ? track.duration - playhead : track.duration) / rate).rounded(.up))
        let clock = String(format: "%d:%02d", seconds / 60, seconds % 60)
        return Text((started ? "-" : "") + clock)
            .font(.system(size: 22, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundColor(isPlaying && seconds <= 30 ? DJTheme.statusWarning : DJTheme.textPrimary)
            .accessibilityLabel(started ? "\(clock) left" : "Length \(clock)")
    }

    @ViewBuilder
    private func mixCountdown(track: TrackCacheEntry, playhead: Double) -> some View {
        if let bars = MixCountdown.barsRemaining(playhead: playhead, mixOut: appState.nextMixStart(track, playhead: playhead), bpm: track.bpm * 4 / track.beatsPerBar) {
            Text(bars <= 1 ? "Mix now" : "Mix in \(bars) bars")
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .monospacedDigit()
                .foregroundColor(bars <= 8 ? DJTheme.statusWarning : DJTheme.textSecondary)
                .help("Bars until the mix should start, so that it ends with this track")
        }
    }

    private func deckPanel(
        deck: DeckIdentifier,
        title: String,
        color: Color,
        track: TrackCacheEntry?,
        isPlaying: Bool,
        isCueActive: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Deck Header
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)

                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(color)

                // In the header row, so going on air never changes the card height.
                if appState.isMasterDeckOnAir(deck) {
                    Label(appState.isMasterSafetyLockEnabled ? "On Air · Locked" : "On Air · Unlocked",
                          systemImage: appState.isMasterSafetyLockEnabled ? "lock.fill" : "lock.open")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(color)
                        .lineLimit(1)
                }

                if track != nil { autoGainBadge(deck: deck).lineLimit(1) }

                Spacer()

                LibraryDeckLoadButton(appState: appState, deck: deck, title: title, color: color)
            }


            if let message = appState.deckLoadMessage(for: deck) {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(DJTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("deckLoadFeedback-\(deck.rawValue)")
            }

            // Track info on the left, the EQ beside it: one row instead of two leaves the faders room to be tall.
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    if let track {
                        Text(LibraryTrackTitle.display((track.relativePath as NSString).lastPathComponent))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(DJTheme.textPrimary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            DeckTempoControl(appState: appState, deck: deck, title: title, track: track, color: color)

                            if !track.musicalKey.isEmpty, track.musicalKey.caseInsensitiveCompare("Unknown") != .orderedSame {
                                Text(track.musicalKey)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(DJTheme.cue)
                            }

                            if track.analyzerVersion == "unanalysed-playback" {
                                Text("Not analyzed")
                                    .font(.system(size: 10, weight: .medium))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundColor(DJTheme.textMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .overlay(Capsule().stroke(DJTheme.border, lineWidth: 1))
                                    .help("Analyze this track for BPM, key, waveform and cues")
                            }
                        }

                        DeckPlayheadReader(isPlaying: isPlaying, playhead: { appState.deckPlayheadSeconds(deck) ?? 0 }) { playhead in
                            // Readable from a step away: time left while playing, length when stopped.
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                deckClock(track: track, playhead: playhead, isPlaying: isPlaying, rate: Double(appState.deckRate(deck)))
                                if isPlaying, !appState.isTransitionRunning { mixCountdown(track: track, playhead: playhead) }
                            }

                            DeckPositionBar(appState: appState, deck: deck, title: title, duration: track.duration,
                                            playhead: playhead,
                                            isLocked: appState.isTransitionBusy || appState.isMasterDeckProtected(deck),
                                            color: color)
                                .id(track.relativePath) // A new track drops a half-finished drag.
                        }
                    } else {
                        Text("No Track Loaded")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(DJTheme.textMuted)

                        Text("Select a track and click Load, or drag it here")
                            .font(.system(size: 10))
                            .foregroundColor(DJTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                DeckEQStrip(appState: appState, levels: appState.mixLevels, deck: deck, color: color)
            }

            // Transport Controls
            HStack(spacing: 8) {
                Button(action: {
                    appState.focusMasterDeck(deck)
                    appState.toggleDeckPlay(deck: deck)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        Text(isPlaying ? "Pause" : "Play")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isPlaying ? DJTheme.background : DJTheme.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: DJTheme.minTouchTarget)
                    .background(isPlaying ? color : DJTheme.cardHeader)
                    .cornerRadius(DJTheme.controlRadius)
                    .overlay(
                        RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                            .stroke(isPlaying ? color : DJTheme.border.opacity(0.8), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressableStyle())
                .disabled(appState.isTransitionBusy)
                .accessibilityIdentifier("deckPlayPauseButton-\(deck.rawValue)")
                .accessibilityLabel(isPlaying ? "Pause \(title)" : "Play \(title)")
                .help("Play or pause. Keyboard: A or B picks the deck, Space plays or pauses it, Shift+Space pauses an on-air deck under Safety Lock.")

                Button {
                    appState.focusMasterDeck(deck)
                    appState.stopDeck(deck: deck)
                } label: {
                    Image(systemName: "stop.fill")
                        .foregroundStyle(DJTheme.textPrimary)
                        .frame(minWidth: 40, minHeight: DJTheme.minTouchTarget) // Wide enough to hit on a trackpad.
                        .background(DJTheme.cardHeader)
                        .cornerRadius(DJTheme.controlRadius)
                        .overlay(RoundedRectangle(cornerRadius: DJTheme.controlRadius).stroke(DJTheme.border.opacity(0.8), lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressableStyle())
                .disabled(appState.isTransitionBusy)
                .accessibilityIdentifier("deckStopButton-\(deck.rawValue)")
                .accessibilityLabel("Stop \(title)")
                .help("Stop and rewind this deck. On-air decks require Safety Lock off.")

                Button(action: {
                    appState.setDeckCueActive(deck: deck, active: !isCueActive)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "headphones")
                        Text("Cue")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isCueActive ? DJTheme.background : DJTheme.cue)
                    .padding(.horizontal, 10)
                    .frame(minHeight: DJTheme.minTouchTarget)
                    .background(isCueActive ? DJTheme.cue : DJTheme.cardHeader)
                    .cornerRadius(DJTheme.controlRadius)
                    .overlay(
                        RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                            .stroke(isCueActive ? DJTheme.cue : DJTheme.border.opacity(0.8), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressableStyle())
                .accessibilityIdentifier("deckCueButton-\(deck.rawValue)")
                .accessibilityLabel("Cue \(title)")
                .help("Listen in headphones before the audience hears it")
            }
        }
        .padding(10)
        .background(DJTheme.cardBackground)
        .cornerRadius(DJTheme.cardRadius)
        .overlay(
            RoundedRectangle(cornerRadius: DJTheme.cardRadius)
                .stroke(appState.focusedMasterDeck == deck ? color.opacity(0.8) : DJTheme.border.opacity(0.6), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deckPanel-\(deck.rawValue)")
        .accessibilityLabel(title)
        .dropDestination(for: LibraryTrackTransfer.self) { items, _ in
            appState.loadDroppedTracks(items, deck: deck)
        }
        .simultaneousGesture(TapGesture().onEnded {
            appState.focusMasterDeck(deck)
            isStudioFocused = true
        })
    }

    @ViewBuilder
    private func autoGainBadge(deck: DeckIdentifier) -> some View {
        if appState.isAutoGainEnabled {
            if appState.isMeasuringLoudness(deck) {
                Text("Gain…")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(DJTheme.textMuted)
                    .help("Measuring loudness to level this track")
            } else if let gain = appState.autoGainDB(deck) {
                Text(abs(gain) < 0.05 ? "Gain 0 dB" : String(format: "Gain %+.1f dB", gain))
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(DJTheme.textSecondary)
                    .help("Keeps every song at a steady volume")
                    .accessibilityIdentifier("deckAutoGain-\(deck.rawValue)")
            }
        }
    }

    private func centerMixerStrip() -> some View {
        VStack(spacing: 6) {
            MasterSafetyLockButton(appState: appState)

            Toggle(isOn: $appState.isAutoGainEnabled) {
                Text("Auto Gain")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(DJTheme.textSecondary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Keeps every song at a steady volume")
            .accessibilityIdentifier("autoGainToggle")

            Text("Crossfader")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(DJTheme.textMuted)

            Slider(
                value: Binding(
                    get: { Double(appState.crossfaderPosition) },
                    set: { appState.updateCrossfader(position: Float($0)) }
                ),
                in: 0.0...1.0
            )
            .controlSize(.large) // Bigger thumb for a trackpad.
            .accessibilityIdentifier("crossfaderSlider")
            .accessibilityLabel("Crossfader")
            .accentColor(DJTheme.textAccent)
            .disabled(appState.isTransitionBusy)

            HStack {
                Text("Deck A")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(DJTheme.deckA)

                Spacer()

                Text("Center")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(DJTheme.textMuted)

                Spacer()

                Text("Deck B")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(DJTheme.deckB)
            }

            Divider()
                .background(DJTheme.border)

            Button(action: {
                appState.toggleTalkover()
            }) {
                HStack(spacing: 4) {
                    Image(systemName: appState.isTalkoverActive ? "speaker.wave.2.bubble.fill" : "speaker.wave.2.bubble")
                    Text("Talkover")
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(appState.isTalkoverActive ? Color.black : DJTheme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: DJTheme.minTouchTarget)
                .background(appState.isTalkoverActive ? Color.yellow : DJTheme.cardHeader)
                .cornerRadius(DJTheme.controlRadius)
                .overlay(
                    RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                        .stroke(appState.isTalkoverActive ? Color.yellow : DJTheme.border.opacity(0.8), lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressableStyle())
            .help("Lowers the music so you can speak over it. Shortcut: T")
        }
        .padding(8)
        .background(DJTheme.cardBackground)
        .cornerRadius(DJTheme.cardRadius)
        .overlay(
            RoundedRectangle(cornerRadius: DJTheme.cardRadius)
                .stroke(DJTheme.border.opacity(0.6), lineWidth: 1)
        )
    }

    private func transitionControls() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Transition")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(DJTheme.textMuted)

                Picker("Transition style", selection: $appState.transitionMacroStyle) {
                    ForEach(TransitionMacroStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .labelsHidden()
                .frame(width: 132)
                .disabled(appState.isTransitionBusy)

                Picker("Phrase bars", selection: $appState.transitionPhraseBars) {
                    ForEach([8, 16, 32], id: \.self) { bars in
                        Text("\(bars) Bars").tag(bars)
                    }
                }
                .labelsHidden()
                .frame(width: 90)
                // A hard cut happens on the next bar line, whatever the length says.
                .disabled(appState.isTransitionBusy || appState.transitionMacroStyle == .hardCutOnDrop)

                Button {
                    Task { await appState.executeTransition() }
                } label: {
                    Label("Mix Now", systemImage: "arrow.left.arrow.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(appState.transitionIsReady && !appState.isTransitionBusy ? DJTheme.master : DJTheme.textMuted)
                        .padding(.horizontal, 8)
                        .frame(minHeight: DJTheme.minTouchTarget)
                        .background(DJTheme.cardHeader)
                        .cornerRadius(DJTheme.controlRadius)
                        .overlay(
                            RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                                .stroke(appState.transitionIsReady && !appState.isTransitionBusy ? DJTheme.master.opacity(0.6) : DJTheme.border.opacity(0.7), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressableStyle())
                .disabled(!appState.transitionIsReady || appState.isTransitionBusy)
                .help("Start the transition now, from where the playing track is")

                Button {
                    Task { await appState.toggleAutoPilot() }
                } label: {
                    Label(appState.isAutoPilotArmed ? "Cancel Auto Mix" : "Mix at Cue", systemImage: "autopilot")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(appState.isAutoPilotArmed ? DJTheme.cue
                            : appState.autoPilotReadinessMessage == nil && !appState.isTransitionBusy ? DJTheme.textPrimary : DJTheme.textMuted)
                        .padding(.horizontal, 8)
                        .frame(minHeight: DJTheme.minTouchTarget)
                        .background(appState.isAutoPilotArmed ? DJTheme.cue.opacity(0.18) : DJTheme.cardHeader)
                        .cornerRadius(DJTheme.controlRadius)
                        .overlay(
                            RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                                .stroke(appState.isAutoPilotArmed ? DJTheme.cue.opacity(0.8) : DJTheme.border.opacity(0.7), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressableStyle())
                .disabled(appState.isAutoPilotArmed ? false : (appState.autoPilotReadinessMessage != nil || appState.isTransitionBusy))
                .help(appState.isAutoPilotArmed
                    ? "Cancel the waiting transition"
                    : (appState.autoPilotReadinessMessage ?? "Start the mix by itself, early enough to end with the playing track"))

                KeepMixingButton(appState: appState)

                if appState.isTransitionBusy {
                    Button {
                        Task { await appState.cancelTransition() }
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(DJTheme.statusError)
                            .padding(.horizontal, 8)
                            .frame(minHeight: DJTheme.minTouchTarget)
                            .background(DJTheme.cardHeader)
                            .cornerRadius(DJTheme.controlRadius)
                            .overlay(
                                RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                                    .stroke(DJTheme.statusError.opacity(0.6), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(StudioPressableStyle())
                    .help("Cancel the waiting transition, or bring back the playing track after a mix")
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                // Readable at a glance: what the transition will do, or why it can't yet.
                if !appState.isAutoPilotArmed { // Then it would describe Mix Now, not the mix that waits.
                    Text(appState.transitionReadinessText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(appState.transitionIsReady ? DJTheme.master : DJTheme.textSecondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .help(appState.transitionReadinessText)
                }

                if let style = appState.suggestedTransitionStyle {
                    Button("Use \(style.displayName)") { appState.transitionMacroStyle = style }
                        .controlSize(.small)
                        .fixedSize()
                        .help("\(style.displayName) works with these two tracks")
                }

                if appState.isTransitionRunning {
                    MixProgressView(levels: appState.mixLevels)
                } else if appState.isAutoPilotArmed {
                    Text("The mix starts by itself")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(DJTheme.textAccent)
                }

                if let error = appState.transitionErrorMessage {
                    Text(error)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(DJTheme.statusError)
                        .lineLimit(1)
                        .help(error)
                }
            }
        }
        .padding(8)
        .background(DJTheme.cardBackground)
        .cornerRadius(DJTheme.cardRadius)
        .overlay(
            RoundedRectangle(cornerRadius: DJTheme.cardRadius)
                .stroke(DJTheme.border.opacity(0.6), lineWidth: 1)
        )
    }

    private func soundboardSection() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            DisclosureGroup(isExpanded: $isSoundboardExpanded) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(appState.soundboardPads) { pad in
                        soundboardPadButton(pad: pad)
                    }
                }
                .padding(.top, 4)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.grid.3x3.fill")
                        .font(.system(size: 9.5))
                        .foregroundColor(DJTheme.textSecondary)
                    Text("Soundboard")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(DJTheme.textPrimary)

                    if !isSoundboardExpanded {
                        Text("F1–F8")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(DJTheme.textMuted)
                    }

                    Spacer()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(DJTheme.cardBackground)
        .cornerRadius(DJTheme.cardRadius)
        .overlay(
            RoundedRectangle(cornerRadius: DJTheme.cardRadius)
                .stroke(DJTheme.border.opacity(0.6), lineWidth: 1)
        )
    }

    private func soundboardPadButton(pad: SoundboardPadSnapshot) -> some View {
        Button(action: {
            appState.triggerSoundboardPad(index: pad.index)
        }) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("[\(pad.keyLabel)]")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(pad.isPlaying ? Color.black : DJTheme.textSecondary)

                    Spacer()

                    Circle()
                        .fill(pad.error != nil ? DJTheme.statusWarning : Color.clear) // Warn only for a file that failed; a playing pad lights up whole.
                        .frame(width: 5, height: 5)
                }

                Text(pad.title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(pad.isPlaying ? Color.black : DJTheme.textPrimary)
                    .lineLimit(1)

                HStack {
                    // The built-in tone is the normal default and needs no label; only a failed file is named.
                    if pad.isFallback, pad.error != nil {
                        Text("File failed · tone")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(pad.isPlaying ? Color.black.opacity(0.8) : DJTheme.textMuted)
                    }

                    Spacer()

                    Text(formatDuration(pad.durationSeconds))
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(pad.isPlaying ? Color.black.opacity(0.8) : DJTheme.textMuted)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(pad.isPlaying ? Color.yellow : DJTheme.cardHeader)
            .cornerRadius(DJTheme.controlRadius)
            .overlay(
                RoundedRectangle(cornerRadius: DJTheme.controlRadius)
                    .stroke(pad.isPlaying ? Color.yellow : (pad.error != nil ? DJTheme.statusWarning.opacity(0.5) : DJTheme.border.opacity(0.7)), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressableStyle())
        .help(pad.error != nil
              ? "Play \(pad.title) (\(pad.keyLabel)). Its sound file could not be used, so a built-in tone plays instead."
              : pad.isFallback
                ? "Play \(pad.title) (\(pad.keyLabel)). Add your own sounds to the 08_Soundboard_SFX folder."
                : "Play \(pad.title) (\(pad.keyLabel))")
    }

    private func formatDuration(_ duration: Double) -> String {
        guard duration.isFinite, duration >= 0.0 else { return "0:00" }
        if duration < 1.0 {
            return String(format: "%.1fs", duration)
        }
        let totalSeconds = Int(duration)
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// The production control owns activation semantics; an event source makes pointer,
/// keyboard and assistive activation reproducible without global AppKit mutation.
@MainActor
struct MasterSafetyLockButton: View {
    @ObservedObject var appState: AppState
    private let currentEvent: @MainActor () -> NSEvent?

    init(appState: AppState, currentEvent: @escaping @MainActor () -> NSEvent? = { NSApplication.shared.currentEvent }) {
        self.appState = appState
        self.currentEvent = currentEvent
    }

    var body: some View {
        button
            .buttonStyle(StudioPressableStyle(hoverFill: true))
            .accessibilityLabel("Master Safety Lock")
            .accessibilityValue(appState.isMasterSafetyLockEnabled ? "On" : "Off")
            .help("Protect on-air deck transport. Shift+Space confirms one pause on the focused deck without unlocking.")
    }

    // Keep the real Button available for an in-process primitive-style activation test.
    var button: some View {
        Button {
            if let event = currentEvent(),
               (event.type == .keyDown || event.type == .keyUp),
               event.isARepeat {
                return
            }
            appState.setMasterSafetyLockEnabled(!appState.isMasterSafetyLockEnabled)
        } label: {
            Label("Safety Lock", systemImage: appState.isMasterSafetyLockEnabled ? "lock.fill" : "lock.open")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(appState.isMasterSafetyLockEnabled ? DJTheme.cue : DJTheme.textSecondary)
                .padding(.horizontal, 6)
                .frame(minHeight: DJTheme.minTouchTarget)
                .contentShape(Rectangle())
        }
    }
}

/// The deck header's production load control; its public SwiftUI action is also used in own-view tests.
@MainActor
struct LibraryDeckLoadButton: View {
    @ObservedObject var appState: AppState
    let deck: DeckIdentifier
    let title: String
    let color: Color

    var button: some View {
        Button {
            appState.focusMasterDeck(deck)
            appState.loadSelectedTrackIntoDeck(deck: deck)
        } label: {
            Label("Load", systemImage: "arrow.down.doc.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(DJTheme.textPrimary)
                .padding(.horizontal, 7)
                .frame(minHeight: DJTheme.minTouchTarget)
                .background(color.opacity(0.18))
                .cornerRadius(DJTheme.chipRadius)
                .overlay(RoundedRectangle(cornerRadius: DJTheme.chipRadius).stroke(color.opacity(0.8), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .help(appState.selectedTrackPath == nil
              ? "Select a library track first. Analysis is optional."
              : "Load the selected library file into \(title). Analysis is optional; Safety Lock and automation still apply.")
        .accessibilityLabel("Load selected track into \(title)")
        .accessibilityIdentifier("deckLoadButton-\(deck.rawValue)")
    }

    var body: some View { button.buttonStyle(StudioPressableStyle()) }
}

private struct MixProgressView: View {
    @ObservedObject var levels: MixLevels

    var body: some View {
        ProgressView(value: levels.progress)
            .frame(width: 120)
        Text("\(Int(levels.progress * 100))%")
            .font(.system(size: 12, weight: .bold))
            .monospacedDigit()
            .foregroundColor(DJTheme.textAccent)
    }
}
