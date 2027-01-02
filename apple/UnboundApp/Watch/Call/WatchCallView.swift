import SwiftUI

struct WatchCallView: View {
    @Bindable var model: WatchModel
    @Bindable var call: WatchCall

    private var ask: WatchAsk? { model.asks(in: call.chat.id).first }

    var body: some View {
        NavigationStack(path: $model.callPath) {
            VStack(spacing: 6) {
                status.font(.footnote).foregroundStyle(WatchStyle.muted).lineLimit(1)
                // Why a call ended needs the room.
                if call.issue == nil {
                    Button { call.interrupt() } label: {
                        WatchMark(size: 84, moving: call.phase == .live && (call.speaking || call.pending > 0))
                    }
                    .buttonStyle(.plain)
                    .disabled(!call.speaking)
                    .accessibilityLabel("Stop talking")
                    .accessibilityHidden(!call.speaking)
                }
                Text(verbatim: call.issue ?? state)
                    .font(.callout).multilineTextAlignment(.center).lineLimit(call.issue == nil ? 3 : nil)
                    .fixedSize(horizontal: false, vertical: call.issue != nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let ask {
                    NavigationLink(value: ask.id) { Text("Needs you").font(.footnote) }
                        .buttonStyle(WatchButtonStyle(kind: .main))
                }
                HStack(spacing: call.canRetry ? 8 : 40) {
                    if call.canRetry {
                        Button("Try again") { model.retryCall(call) }
                            .buttonStyle(WatchButtonStyle(kind: .main))
                    }
                    if call.phase != .ended {
                        Button(call.muted ? "Unmute" : "Mute", systemImage: call.muted ? "mic.slash.fill" : "mic.fill") { call.muted.toggle() }
                            .buttonStyle(WatchRoundStyle(kind: call.muted ? .main : .plain))
                    }
                    Button(call.phase == .ended ? "Close" : "End call", systemImage: "xmark") { close() }
                        .buttonStyle(WatchRoundStyle(kind: call.phase == .ended ? .plain : .end))
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: String.self) { WatchAskView(model: model, askID: $0) }
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var status: some View {
        switch call.phase {
        case .connecting: Text("Connecting…")
        case .reconnecting: Text("Reconnecting…")
        case .ended: Text("Call ended")
        case .live: Text("\(Text(verbatim: call.chat.sidebarTitle)) · \(Text(call.began ?? .now, style: .timer))")
        }
    }

    private var state: String {
        guard call.phase == .live else { return "" }
        if call.speaking { return String(localized: "Talking") }
        if call.pending > 0 { return String(localized: "Thinking") }
        return call.muted ? String(localized: "Muted") : String(localized: "Listening")
    }

    private func close() {
        call.end()
        model.call = nil
    }
}
