import SwiftUI

extension OCLiveCall {
    var motion: OCVoiceBars.Motion { muted ? .muted : phase == .live ? .live : .still }
}

/// Starts live voice, shows in place that it is on, and ends it. No window opens.
struct OCLiveButton: View {
    let call: OCLiveCall?
    let enabled: Bool
    let start: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var on: Bool { call?.isOn == true }

    var body: some View {
        Button {
            if let call, call.isOn { call.end() } else { start() }
        } label: {
            ZStack {
                Circle().fill(on ? palette.accentInk : palette.primaryButtonBackground)
                OCVoiceBars(motion: call.flatMap { $0.isOn ? $0.motion : nil } ?? .still,
                            tint: on ? palette.surface : palette.primaryButtonForeground)
                    .frame(width: 20, height: 18)
            }
            .frame(width: 40, height: 40)
            .opacity(call?.phase == .loading || call?.phase == .connecting ? 0.6 : 1)
            .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: call?.phase)
        // The last call still has the microphone while it ends.
        .disabled(!on && (!enabled || call?.phase == .ending))
        .accessibilityLabel(on ? "End live voice" : "Live voice")
        .accessibilityValue(status)
        .accessibilityHint(on ? "" : "Starts talking with this conversation.")
        .help(on ? "End live voice" : "Live voice")
        .accessibilityIdentifier("conversation.voice")
    }

    private var status: LocalizedStringKey {
        switch call?.phase {
        case .loading, .connecting: "Connecting"
        case .reconnecting: "Reconnecting"
        case .live: call?.muted == true ? "Muted" : "Live"
        case .ending: "Ending"
        case .unavailable, .ended, nil: ""
        }
    }
}

struct OCLiveMuteButton: View {
    let call: OCLiveCall
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button { call.toggleMute() } label: {
            Image(systemName: call.muted ? "mic.slash" : "mic").font(.title3)
                .foregroundStyle(call.muted ? palette.warn : palette.ink)
                .ocIconSize().frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!call.canToggleMute).opacity(call.canToggleMute ? 1 : 0.45)
        .accessibilityLabel(call.muted ? "Unmute" : "Mute").help(call.muted ? "Unmute" : "Mute")
        .accessibilityIdentifier("voice.mute")
    }
}

/// Live voice has the microphone, so the dictation button's place mutes it.
struct OCMutesLiveVoice: ViewModifier {
    let call: OCLiveCall?

    func body(content: Content) -> some View {
        let live = call.flatMap { $0.isOn ? $0 : nil }
        // The dictation button stays in place, because the last words can still be on their way.
        content.opacity(live == nil ? 1 : 0).allowsHitTesting(live == nil).accessibilityHidden(live != nil)
            .overlay { if let live { OCLiveMuteButton(call: live) } }
    }
}

/// The bar for whatever uses the microphone, unless the message box below it already shows that.
struct OCMicrophoneBar: View {
    let workspace: OCWorkspace
    /// The chat below this bar. Without one, the bar has the controls for live voice too.
    var chat: OCThread?
    let openDraft: () -> Void
    let openVoice: () -> Void
    let openConnections: () -> Void
    @AppStorage("unbound.voice.costSeen") private var costSeen = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            if let call = workspace.voice, call.isOngoing, let issue = call.requestIssue {
                OCLiveNotice(text: issue, id: "voice.requestIssue",
                             retry: call.canRetryRequest ? { call.retryRequest() } : nil) { call.dismissRequestIssue() }
            }
            if let call = workspace.voice, call.phase == .reconnecting, !elsewhere(call) {
                Text("Reconnecting…")
                    .font(.footnote).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("voice.reconnecting")
            }
            controls
        }
    }

    @ViewBuilder private var controls: some View {
        if let call = workspace.voice, let issue = call.issue, call.phase == .ended || call.phase == .unavailable {
            OCLiveNotice(text: issue, id: "voice.unavailable",
                         connections: call.needsConnection ? {
                             workspace.dismissVoice()
                             openConnections()
                         } : nil,
                         retry: call.canRetryCatalog ? { call.retryCatalog() } : nil) { workspace.dismissVoice() }
        } else if let call = workspace.voice, call.isOn, elsewhere(call) {
            OCLiveBar(call: call, chat: chat?.session.archivedAt == nil ? chat : nil, open: openVoice) { workspace.moveVoice(to: $0) }
        } else if workspace.voice?.isOn == true, !costSeen {
            OCLiveNotice(text: String(localized: "OpenAI processes what you say and charges your API account."),
                         id: "voice.cost") { costSeen = true }
        } else {
            OCSpokenDraftBar(workspace: workspace, chat: chat, open: openDraft)
        }
    }

    private func elsewhere(_ call: OCLiveCall) -> Bool {
        guard let chat, chat.session.archivedAt == nil else { return true }
        return chat !== call.thread || call.asking.map { $0.thread !== chat } == true
    }
}

/// Says who live voice talks with while another conversation or page is on screen.
private struct OCLiveBar: View {
    let call: OCLiveCall
    let chat: OCThread?
    let open: () -> Void
    let move: (OCThread) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let asking = call.asking.flatMap { $0.thread === chat ? nil : $0 }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                words(asking)
                actions(asking)
            }
            VStack(alignment: .leading, spacing: 4) {
                words(asking)
                actions(asking)
            }
        }
        .ocBar(id: "voice.elsewhere")
    }

    private func words(_ asking: OCLiveCall.Place?) -> some View {
        Button(action: open) {
            HStack(spacing: 11) {
                OCVoiceBars(motion: call.motion, tint: palette.accentInk).frame(width: 20, height: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(heading(asking: asking != nil)).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                    if asking != nil, call.phase == .reconnecting {
                        Text("Reconnecting…").font(.footnote).foregroundStyle(palette.muted)
                    }
                    // A long title is cut short instead of asking for a second row.
                    Text(verbatim: (asking ?? call.place).title).font(.footnote).foregroundStyle(palette.muted).lineLimit(1)
                        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this conversation.")
        .accessibilityIdentifier("voice.elsewhere.open")
    }

    private func actions(_ asking: OCLiveCall.Place?) -> some View {
        HStack(spacing: 2) {
            if let chat {
                if asking == nil, call.phase == .live {
                    OCBarAction(title: "Move here") { move(chat) }.accessibilityIdentifier("voice.elsewhere.move")
                }
            } else {
                OCLiveMuteButton(call: call)
                OCBarAction(title: "End", tint: palette.warn) { call.end() }.accessibilityIdentifier("voice.elsewhere.end")
            }
        }
    }

    private func heading(asking: Bool) -> LocalizedStringKey {
        if asking { return "Needs your answer in" }
        if call.phase == .reconnecting { return "Reconnecting…" }
        return call.phase != .live ? "Connecting with" : call.muted ? "Muted, talking with" : "Talking with"
    }
}

private struct OCLiveNotice: View {
    let text: String
    let id: String
    var connections: (() -> Void)?
    var retry: (() -> Void)?
    let dismiss: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: text).font(.subheadline).foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                .accessibilityIdentifier(id)
            HStack(spacing: 2) {
                Spacer(minLength: 0)
                if let connections {
                    OCBarAction(title: "Open connections", perform: connections).accessibilityIdentifier("voice.connections")
                }
                if let retry {
                    OCBarAction(title: "Try again", perform: retry).accessibilityIdentifier("voice.retry")
                }
                OCBarAction(title: "OK", perform: dismiss).accessibilityIdentifier("voice.close")
            }
        }
        .ocBar(id: "voice.notice")
    }
}

struct OCLiveCaptionLine: View {
    let line: OCLiveTranscript.Line
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(line.speaker.name).font(.caption.weight(.medium)).foregroundStyle(palette.muted)
            Text(verbatim: line.text).font(.body).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct OCLiveCaptionBlock: View {
    let transcript: OCLiveTranscript
    let history: OCLiveTranscriptWriter
    let reading: () -> Void
    @Binding var expanded: Set<String>
    @Environment(\.duetPalette) private var palette

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded.contains(transcript.path) }, set: { value in
            reading()
            if value { expanded.insert(transcript.path) }
            else { expanded.remove(transcript.path) }
        })) {
            VStack(alignment: .leading, spacing: 13) {
                ForEach(transcript.lines) { OCLiveCaptionLine(line: $0) }
                if history.status[transcript.path] == .failed {
                    Button("Retry saving captions", systemImage: "arrow.clockwise") {
                        history.retry(transcript.path)
                    }
                    .font(.footnote).foregroundStyle(palette.warn)
                }
            }
            .padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("conversation.voice.captions")
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Label("Voice call captions", systemImage: "waveform").font(.subheadline.weight(.semibold))
                Text(transcript.started.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(palette.muted)
                if let status = history.status[transcript.path], status != .saved {
                    Text(status == .saving ? "Saving captions…" : "Captions couldn’t be saved")
                        .font(.caption).foregroundStyle(status == .saving ? palette.muted : palette.warn)
                }
            }
        }
        .foregroundStyle(palette.ink)
        .padding(12).background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityIdentifier("conversation.voice.transcript")
        .ocKeepsInView(open: expanded.contains(transcript.path))
    }
}
