import SwiftUI

struct WatchLinkView: View {
    let model: WatchModel

    var body: some View {
        WatchNotice(symbol: nil, title: "Connect your Watch",
                    text: model.problem ?? "Keep your iPhone near just for setup.") {
            Button { Task { await model.connect() } } label: {
                if model.linking { ProgressView().tint(WatchStyle.onLight).accessibilityLabel("Connecting") } else { Text("Connect") }
            }
            .buttonStyle(WatchButtonStyle(kind: .main))
            .disabled(model.linking)
        }
    }
}

struct WatchHome: View {
    let model: WatchModel

    var body: some View {
        Group {
            if model.faceVoiceDeadline != nil {
                ProgressView("Connecting…")
            } else if model.homeChats.isEmpty, let problem = model.problem {
                WatchNotice(symbol: "wifi.slash", title: "No connection", text: problem) {
                    Button("Try again") { Task { await model.retryConnection() } }.buttonStyle(WatchButtonStyle(kind: .main))
                    Button("Connect again") { model.disconnect() }.buttonStyle(WatchButtonStyle())
                }
            } else if model.homeChats.isEmpty, let problem = model.faceVoiceProblem {
                WatchNotice(symbol: nil, title: "Live voice didn’t start", text: problem) {
                    Button("Try again") { Task { await model.retryConnection() } }.buttonStyle(WatchButtonStyle(kind: .main))
                }
            } else if model.homeChats.isEmpty, !model.loaded {
                ProgressView().accessibilityLabel("Loading your chats")
            } else {
                list
            }
        }
        // Coming back from a chat shouldn't wait for the next round.
        .task { await model.refresh() }
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 6) {
                Button { model.talk(in: nil) } label: { Label("Talk", systemImage: "waveform").font(.title3.weight(.semibold)) }
                    .buttonStyle(WatchButtonStyle(kind: .main))
                    .disabled(model.everything == nil)
                    .accessibilityHint("Starts a live call")
                if let problem = model.problem ?? model.faceVoiceProblem {
                    Text(verbatim: problem).font(.footnote).foregroundStyle(WatchStyle.muted).multilineTextAlignment(.center)
                } else if !model.loaded {
                    Text("Updating…").font(.footnote).foregroundStyle(WatchStyle.muted)
                }
                ForEach(model.homeChats) { chat in
                    let busy = model.busy.contains(chat.id)
                    let asks = model.asks(in: chat.id)
                    row(.chat(chat.id), title: chat.sidebarTitle,
                        detail: !asks.isEmpty ? String(localized: "Needs you") : busy ? String(localized: "Working") : when(chat),
                        dot: !asks.isEmpty ? WatchStyle.spark : busy ? WatchStyle.work : WatchStyle.quiet)
                }
            }
        }
    }

    private func when(_ chat: OCSession) -> String {
        guard let date = chat.updatedAt else { return "" }
        return Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day())
    }

    private func row(_ place: WatchPlace, title: String, detail: String, dot: Color) -> some View {
        NavigationLink(value: place) {
            HStack(spacing: 9) {
                Circle().fill(dot).frame(width: 9, height: 9).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.body.weight(.semibold)).lineLimit(2)
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.footnote).foregroundStyle(WatchStyle.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(WatchStyle.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}
