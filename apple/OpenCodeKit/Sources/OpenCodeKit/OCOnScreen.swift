import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
import UIKit.UIGestureRecognizerSubclass
#endif

/// An alert that is about to go out, or has just arrived.
struct OCAlertSubject: Equatable, Sendable {
    let id: String?
    let type: String
    let sessionID: String?
    /// The worker that asks, when the alert names its main conversation.
    let openID: String?

    /// The stock OnScreen hook treats plugin notifications keyed by their
    /// conversation as replies, but the delivered notification keeps its type.
    var isChatKeyedPluginReply: Bool {
        guard type == "plugin", let id, !id.isEmpty else { return false }
        return id == sessionID
    }

    /// Whether the open conversation shows what the alert says. A usage limit, for example, isn't in the chat.
    var isInConversation: Bool {
        switch type {
        case "turn", "form", "permission": true
        default: ["unbound.proactive.brief", "unbound.proactive.check"].contains(id)
        }
    }

    /// A question or approval still needs an answer after it has been seen.
    var needsAnswer: Bool { type == "form" || type == "permission" }
}

/// The conversations this device is showing right now, one for each window.
@MainActor
final class OCOnScreen {
    static let shared = OCOnScreen()
    static let pluginID = "unbound.onscreen"

    private struct Chat {
        weak var workspace: OCWorkspace?
        let sessionID: String
    }

    private var chats: [UUID: Chat] = [:]
    private var lastUse = ContinuousClock.now
    private let ownerIsHere: @MainActor (_ lastUse: ContinuousClock.Instant) -> Bool

    init(ownerIsHere: @escaping @MainActor (_ lastUse: ContinuousClock.Instant) -> Bool = OCOnScreen.ownerIsHere) {
        self.ownerIsHere = ownerIsHere
    }

    /// The owner touched the screen, typed, or opened a conversation.
    func used(at time: ContinuousClock.Instant = .now) { lastUse = time }

    func show(_ sessionID: String?, in workspace: OCWorkspace, window: UUID) {
        if sessionID != nil { used() }
        let previous = chats[window]
        chats[window] = sessionID.map { Chat(workspace: workspace, sessionID: $0) }
        forgetListenCandidate(ifHidden: previous)
    }

    func leave(window: UUID) {
        let previous = chats.removeValue(forKey: window)
        forgetListenCandidate(ifHidden: previous)
    }

    func isShowing(_ sessionID: String, in workspace: OCWorkspace) -> Bool {
        chats.values.contains { $0.workspace === workspace && $0.sessionID == sessionID }
    }

    private func forgetListenCandidate(ifHidden previous: Chat?) {
        guard let previous, let workspace = previous.workspace, !isShowing(previous.sessionID, in: workspace) else { return }
        workspace.replySpeech.conversationHidden(previous.sessionID)
    }

    func showsForegroundAlert(_ alert: OCAlertSubject, serverOrigin: String?) -> Bool {
        guard alert.isChatKeyedPluginReply else { return shows(alert) }
        guard let serverOrigin else { return false }
        // Reuse the turn rules, but only for the named conversation, not an
        // unrelated worker hinted at in a plugin's data.
        let reply = OCAlertSubject(id: alert.id, type: "turn", sessionID: alert.sessionID, openID: nil)
        return chats.values.contains { chat in
            guard chat.sessionID == reply.sessionID, let shown = chat.workspace,
                  (try? OCPushClient.origin(of: shown.api.baseURL)) == serverOrigin else { return false }
            return shows(reply, in: shown)
        }
    }

    /// False without a live connection, because the conversation may then be out of date.
    func shows(_ alert: OCAlertSubject, in workspace: OCWorkspace? = nil) -> Bool {
        guard alert.isInConversation, ownerIsHere(lastUse) else { return false }
        return chats.values.contains { chat in
            guard let shown = chat.workspace, shown.isOnline, workspace == nil || shown === workspace else { return false }
            return chat.sessionID == alert.sessionID || chat.sessionID == alert.openID
        }
    }

    /// The server asks before each alert. Silence lets the alert out, so only a yes is sent.
    func answer(_ event: OCValue, from workspace: OCWorkspace) {
        let data = event["data"]
        guard let ask = data["ask"].string, let type = data["type"].string,
              let directory = event["location"]["directory"].string,
              shows(OCAlertSubject(id: data["id"].string, type: type, sessionID: data["sessionID"].string,
                                   openID: data["openID"].string), in: workspace) else { return }
        let api = workspace.api
        Task {
            _ = try? await api.send("POST", "/api/rpc/\(Self.pluginID)/seen", body: ["input": ["ask": .string(ask)]],
                                    query: OCAPI.location(directory))
        }
    }

    /// A conversation can stay open with nobody there, on a Mac or on an iPad that never locks.
    /// Then a reply must still alert the owner's other devices.
    private static func ownerIsHere(_ lastUse: ContinuousClock.Instant) -> Bool {
        #if os(macOS)
        guard NSApplication.shared.isActive, NSApplication.shared.keyWindow?.isMiniaturized == false,
              let anyInput = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput) < 120
        #else
        // Dictation keeps the screen on, and nobody touches it while they speak.
        return UIApplication.shared.isIdleTimerDisabled || isRecent(lastUse)
        #endif
    }

    /// Long enough to read along without touching the screen.
    static func isRecent(_ lastUse: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Bool {
        lastUse.duration(to: now) < .seconds(5 * 60)
    }
}

private struct OCShowsConversation: ViewModifier {
    let workspace: OCWorkspace
    let sessionID: String?
    @State private var window = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: sessionID, initial: true) { _, id in OCOnScreen.shared.show(id, in: workspace, window: window) }
            .onDisappear { OCOnScreen.shared.leave(window: window) }
            #if os(iOS)
            .background(OCNoticesTouches().accessibilityHidden(true))
            // The keyboard has a window of its own, so its keys aren't touches in this one.
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidChangeNotification)) { _ in OCOnScreen.shared.used() }
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) { _ in OCOnScreen.shared.used() }
            #endif
    }
}

#if os(iOS)
/// Notes each touch anywhere in the window, sheets included, without taking part in it.
private struct OCNoticesTouches: UIViewRepresentable {
    func makeUIView(context: Context) -> WindowView { WindowView() }
    func updateUIView(_ view: WindowView, context: Context) {}

    final class WindowView: UIView {
        private let touches = Touches(target: nil, action: nil)

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            touches.cancelsTouchesInView = false
            touches.delaysTouchesEnded = false
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            touches.view?.removeGestureRecognizer(touches)
            newWindow?.addGestureRecognizer(touches)
        }
    }

    final class Touches: UIGestureRecognizer {
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            OCOnScreen.shared.used()
            state = .failed
        }
    }
}
#endif

extension View {
    /// Keeps the conversation that is open here from alerting its owner. Pass nil while it is covered or in the background.
    func ocOnScreen(_ sessionID: String?, in workspace: OCWorkspace) -> some View {
        modifier(OCShowsConversation(workspace: workspace, sessionID: sessionID))
    }
}
