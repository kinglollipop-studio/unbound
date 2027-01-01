import AVFoundation
import Observation
import SwiftUI

struct OCVoicePicker<Status: View>: View {
    @Binding var selected: String
    let canChoose: () -> Bool
    @ViewBuilder let status: () -> Status
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @AccessibilityFocusState private var focusedSample: OCVoiceOption?
    @State private var sample = OCVoiceSamplePlayer()

    var body: some View {
        OCSettingsScroll(title: String(localized: "Choose a voice")) {
            OCSettingsGroup(String(localized: "Recommended")) {
                ForEach(OCVoiceOption.all.prefix(2), content: row)
            }
            OCSettingsGroup(String(localized: "Other voices"),
                            note: String(localized: "Tap a name to choose it for your next call. Play a sample without changing your voice. Samples are AI-generated.")) {
                ForEach(OCVoiceOption.all.dropFirst(2), content: row)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { status() }
        .toolbar { OCFinishToolbarItem { Button("Done") { dismiss() }.keyboardShortcut(nil) } }
        .ocOnEscape {
            if sample.active != nil { sample.stop() } else { dismiss() }
        }
        .onDisappear { sample.stop() }
        .onChange(of: phase) { _, phase in if phase != .active { sample.stop() } }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)) { _ in sample.stop() }
        #endif
        .onChange(of: sample.failed) { _, voice in
            if voice != nil { AccessibilityNotification.Announcement(String(localized: "Sample couldn’t play.")).post() }
        }
        .onChange(of: sample.playing) { _, voice in
            if let voice { AccessibilityNotification.Announcement(String(localized: "Playing \(voice.name)")).post() }
        }
    }

    private func row(_ voice: OCVoiceOption) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                let isSelected = selected == voice.rawValue
                Button {
                    if selected != voice.rawValue { selected = voice.rawValue }
                } label: {
                    HStack(spacing: 10) {
                        Text(verbatim: voice.name).fontWeight(isSelected ? .semibold : .regular)
                            .fixedSize(horizontal: false, vertical: true)
                        if isSelected {
                            Image(systemName: "checkmark").font(.callout.weight(.semibold))
                                .foregroundStyle(palette.accentInk).accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(palette.ink)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .disabled(!canChoose())
                .accessibilityIdentifier("settings.voice.option." + voice.rawValue)

                let playing = sample.active == voice
                if sample.playing == voice && !typeSize.isAccessibilitySize {
                    Image(systemName: "waveform").foregroundStyle(palette.muted).accessibilityHidden(true)
                }
                Button {
                    sample.toggle(voice)
                } label: {
                    Group {
                        if playing && sample.loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: playing ? "stop.fill" : "play.fill")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .frame(width: 32, height: 32)
                    .foregroundStyle(sample.playing == voice ? palette.surface : palette.accentInk)
                    .background(sample.playing == voice ? palette.accentInk : palette.hover, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 7)
                .accessibilityLabel(playing ? Text("Stop \(voice.name) sample") : Text("Play \(voice.name) sample"))
                .accessibilityValue(playing ? (sample.loading ? Text("Loading") : Text("Playing")) : Text(""))
                .accessibilityHint(Text("AI-generated voice preview"))
                .accessibilityFocused($focusedSample, equals: voice)
                .accessibilityIdentifier("settings.voice.sample." + voice.rawValue)
            }
            if sample.failed == voice {
                OCSettingsProblem(text: String(localized: "Sample couldn’t play.")) {
                    focusedSample = voice
                    sample.toggle(voice)
                }
                .padding(.bottom, 10)
            }
        }
    }
}

/// Samples are local clips. Stopping or switching samples never changes the selected voice.
@MainActor @Observable
private final class OCVoiceSamplePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var active: OCVoiceOption?
    private(set) var loading = false
    private(set) var failed: OCVoiceOption?
    var playing: OCVoiceOption? { loading ? nil : active }
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var load: Task<Void, Never>?

    func toggle(_ voice: OCVoiceOption) {
        let wasActive = active == voice
        stop()
        failed = nil
        guard !wasActive else { return }
        guard let url = voice.previewURL else {
            failed = voice
            return
        }
        active = voice
        loading = true
        load = Task { [weak self] in
            do {
                let data = try await Task.detached { try Data(contentsOf: url) }.value
                guard let self, !Task.isCancelled else { return }
                let player = try AVAudioPlayer(data: data)
                player.delegate = self
                self.player = player
                if player.play() {
                    loading = false
                } else {
                    finish(successfully: false)
                }
            } catch {
                if !Task.isCancelled { self?.finish(successfully: false) }
            }
        }
    }

    func stop() {
        load?.cancel()
        load = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        active = nil
        loading = false
    }

    private func finish(successfully: Bool) {
        let voice = active
        stop()
        if !successfully { failed = voice }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(ObjectIdentifier(player), successfully: flag)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finished(ObjectIdentifier(player), successfully: false)
    }

    private nonisolated func finished(_ identifier: ObjectIdentifier, successfully: Bool) {
        Task { @MainActor in
            guard let player, ObjectIdentifier(player) == identifier else { return }
            finish(successfully: successfully)
        }
    }
}
